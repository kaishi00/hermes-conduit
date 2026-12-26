//
//  CapabilityCatalogModels.swift
//  Conduit
//
//  What Settings > Skills & tools reads beyond the installed skills and
//  toolsets (Models.swift): the official skills catalog, tool call counts,
//  a toolset's providers, MCP servers and their catalog (Connectors), and
//  agent plugins and their catalog. Shapes follow Hermes' dashboard routes,
//  the same ones Hermes Desktop's Capabilities page reads.
//

import Foundation

// MARK: - Skills

/// A skill in Hermes' official optional-skills catalog
/// (`GET /api/skills/hub/official`).
struct OfficialSkill: Identifiable, Equatable {
    var id: String { identifier }
    let name: String
    let identifier: String
    var description: String
    var category: String
    var tags: [String]
    var installed: Bool

    init?(_ value: Any) {
        guard let dict = value as? [String: Any],
              let name = dict["name"] as? String, !name.isEmpty else { return nil }
        let identifier = (dict["identifier"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name
        self.name = name
        self.identifier = identifier
        description = dict["description"] as? String ?? ""
        category = (dict["category"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "general"
        tags = (dict["tags"] as? [Any])?.compactMap { $0 as? String } ?? []
        installed = dict["installed"] as? Bool ?? false
    }

    init(name: String, identifier: String, description: String = "", category: String = "general", tags: [String] = [], installed: Bool = false) {
        self.name = name
        self.identifier = identifier
        self.description = description
        self.category = category
        self.tags = tags
        self.installed = installed
    }
}

struct OfficialSkillGroup: Identifiable, Equatable {
    var id: String { category }
    let category: String
    let skills: [OfficialSkill]
}

enum CapabilitySkillOrdering {
    /// Hermes Desktop's order: the most used first (or least, flipped), then
    /// by name.
    static func sorted(_ skills: [CapabilitySkill], mostUsedFirst: Bool) -> [CapabilitySkill] {
        skills.sorted { lhs, rhs in
            let lhsUsage = lhs.usage ?? 0
            let rhsUsage = rhs.usage ?? 0
            if lhsUsage != rhsUsage {
                return mostUsedFirst ? lhsUsage > rhsUsage : lhsUsage < rhsUsage
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    static func matches(_ skill: CapabilitySkill, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return skill.name.localizedCaseInsensitiveContains(query)
            || skill.description?.localizedCaseInsensitiveContains(query) == true
            || skill.category?.localizedCaseInsensitiveContains(query) == true
    }

    /// Catalog rows not installed yet, A-Z. A row whose name is already
    /// installed (from another source) is left out too.
    static func available(_ catalog: [OfficialSkill], installedNames: Set<String>, query: String) -> [OfficialSkill] {
        catalog
            .filter { !$0.installed && !installedNames.contains($0.name) }
            .filter { entry in
                guard !query.isEmpty else { return true }
                return entry.name.localizedCaseInsensitiveContains(query)
                    || entry.description.localizedCaseInsensitiveContains(query)
                    || entry.category.localizedCaseInsensitiveContains(query)
                    || entry.tags.contains { $0.localizedCaseInsensitiveContains(query) }
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The categories the skills to install fall in, by their shown name,
    /// and `keeping` while it's picked even if none of them is in it.
    static func categories(_ skills: [OfficialSkill], keeping: String? = nil) -> [String] {
        Array(Set(skills.map(\.category) + [keeping].compactMap { $0 }))
            .sorted { lhs, rhs in
                // Two spellings can share a shown name: the raw one breaks the tie.
                switch prettyCategory(lhs).localizedCaseInsensitiveCompare(prettyCategory(rhs)) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: return lhs < rhs
                }
            }
    }

    /// The skills to install by category, the categories A-Z by their shown
    /// name and each one's skills in the order given; only `category`'s
    /// when one is picked.
    static func grouped(_ skills: [OfficialSkill], category: String?) -> [OfficialSkillGroup] {
        categories(skills)
            .filter { category == nil || $0 == category }
            .map { name in OfficialSkillGroup(category: name, skills: skills.filter { $0.category == name }) }
    }

    /// `software_development` reads "Software Development", and
    /// `autonomous-ai-agents` "Autonomous AI Agents".
    static func prettyCategory(_ category: String?) -> String {
        let raw = (category ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let words = (raw.isEmpty ? "general" : raw)
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
        return words.map { word in
            if acronyms.contains(word.lowercased()) { return word.uppercased() }
            return word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }

    /// Words a category name spells in capitals.
    private static let acronyms: Set<String> = ["ai", "api", "cli", "llm", "mcp", "ml", "seo", "sql", "ui", "ux"]
}

/// A SKILL.md split into its frontmatter fields and its body.
struct SkillFrontmatter: Equatable {
    struct Field: Equatable {
        let key: String
        let value: String
    }

    var fields: [Field]
    var body: String

    /// Top-level `key: value` lines between the opening `---` fences, as
    /// Desktop's skill pane reads them; nested lines stay out of the grid.
    static func parse(_ text: String) -> SkillFrontmatter {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let close = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else {
            return SkillFrontmatter(fields: [], body: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        var fields: [Field] = []
        for line in lines[1..<close] {
            guard let first = line.first, !first.isWhitespace, first != "#", first != "-",
                  let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let quote = value.first, quote == "\"" || quote == "'", value.last == quote {
                value = String(value.dropFirst().dropLast())
            }
            guard !key.isEmpty, !value.isEmpty else { continue }
            fields.append(Field(key: key, value: value))
        }
        let body = lines[(close + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return SkillFrontmatter(fields: fields, body: body)
    }
}

// MARK: - Tools

enum CapabilityToolsetOrdering {
    /// Toolsets Hermes Desktop leaves off its Tools tab: platform plumbing
    /// rather than tools a person turns on.
    static let hidden: Set<String> = ["discord", "discord_admin", "yuanbao", "context_engine", "moa"]

    static func isVisible(_ toolset: CapabilityToolset) -> Bool {
        !hidden.contains(toolset.name)
    }

    /// The label without a leading emoji, or the name when Hermes sends none.
    static func label(_ toolset: CapabilityToolset) -> String {
        let raw = toolset.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else {
            return toolset.name.replacingOccurrences(of: "_", with: " ").capitalized
        }
        return strippedLabel(raw) ?? raw
    }

    /// A toolset title without its leading emoji (an older Hermes keeps it
    /// in the dashboard's label). Nil when nothing else is left. Also names
    /// a step's tool (`ToolCatalog`).
    static func strippedLabel(_ label: String?) -> String? {
        let raw = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stripped = String(raw.drop { character in
            character.unicodeScalars.contains { $0.properties.isEmojiPresentation || $0.properties.generalCategory == .otherSymbol }
                || character.unicodeScalars.allSatisfy { $0.properties.isVariationSelector || $0 == "\u{200D}" }
                || character.isWhitespace
        })
        return stripped.isEmpty ? nil : stripped
    }

    /// Calls of every tool in the set.
    static func calls(_ toolset: CapabilityToolset, counts: [String: Int]) -> Int {
        (toolset.tools ?? []).reduce(0) { $0 + (counts[$1] ?? 0) }
    }

    static func matches(_ toolset: CapabilityToolset, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return toolset.name.localizedCaseInsensitiveContains(query)
            || label(toolset).localizedCaseInsensitiveContains(query)
            || toolset.description?.localizedCaseInsensitiveContains(query) == true
            || (toolset.tools ?? []).contains { $0.localizedCaseInsensitiveContains(query) }
    }

    /// The most called first (or least, flipped), then by label.
    static func sorted(_ toolsets: [CapabilityToolset], counts: [String: Int], mostUsedFirst: Bool) -> [CapabilityToolset] {
        toolsets.sorted { lhs, rhs in
            let lhsCalls = calls(lhs, counts: counts)
            let rhsCalls = calls(rhs, counts: counts)
            if lhsCalls != rhsCalls {
                return mostUsedFirst ? lhsCalls > rhsCalls : lhsCalls < rhsCalls
            }
            return label(lhs).localizedCaseInsensitiveCompare(label(rhs)) == .orderedAscending
        }
    }

    /// `sorted` in the order the list first showed: see `CapabilityHeldOrder`.
    static func holding(_ sorted: [CapabilityToolset], shownOrder: [String]) -> [CapabilityToolset] {
        CapabilityHeldOrder.holding(sorted, name: \.name, shownOrder: shownOrder)
    }

    /// Per-tool call counts from `GET /api/analytics/usage` (`tools`).
    static func toolCallCounts(from response: [String: Any]) -> [String: Int] {
        let rows = response["tools"] as? [Any] ?? []
        var counts: [String: Int] = [:]
        for row in rows {
            guard let dict = row as? [String: Any],
                  let tool = dict["tool"] as? String,
                  let count = dict["count"] as? Int else { continue }
            counts[tool, default: 0] += count
        }
        return counts
    }
}

/// A toolset's backends and the keys each needs
/// (`GET /api/tools/toolsets/{name}/config`).
struct ToolsetConfig: Equatable {
    struct EnvVar: Equatable, Identifiable {
        var id: String { key }
        let key: String
        var prompt: String
        var url: String?
        var isSet: Bool
    }

    struct Provider: Equatable, Identifiable {
        var id: String { name }
        let name: String
        var badge: String
        var tag: String
        var envVars: [EnvVar]
        var managedNousFeature: String?
        var isActive: Bool
        /// ready, needs_setup, needs_auth or needs_keys.
        var status: String
        /// The web toolset's backend key and the capabilities (search,
        /// extract) it can serve.
        var webBackend: String?
        var capabilities: [String]
    }

    var hasCategory: Bool
    var providers: [Provider]
    var activeProvider: String?
    var activeSearchBackend: String?
    var activeExtractBackend: String?
    var searchViaNous: Bool
    var extractViaNous: Bool

    init(_ dict: [String: Any]) {
        hasCategory = dict["has_category"] as? Bool ?? false
        activeProvider = dict["active_provider"] as? String
        activeSearchBackend = dict["active_search_backend"] as? String
        activeExtractBackend = dict["active_extract_backend"] as? String
        searchViaNous = dict["search_via_nous"] as? Bool ?? false
        extractViaNous = dict["extract_via_nous"] as? Bool ?? false
        providers = (dict["providers"] as? [Any] ?? []).compactMap { value in
            guard let row = value as? [String: Any], let name = row["name"] as? String else { return nil }
            let envVars: [EnvVar] = (row["env_vars"] as? [Any] ?? []).compactMap { value in
                guard let env = value as? [String: Any], let key = env["key"] as? String else { return nil }
                return EnvVar(
                    key: key,
                    prompt: (env["prompt"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? key,
                    url: env["url"] as? String,
                    isSet: env["is_set"] as? Bool ?? false
                )
            }
            return Provider(
                name: name,
                badge: row["badge"] as? String ?? "",
                tag: row["tag"] as? String ?? "",
                envVars: envVars,
                managedNousFeature: row["managed_nous_feature"] as? String,
                isActive: row["is_active"] as? Bool ?? false,
                status: row["status"] as? String ?? "",
                webBackend: row["web_backend"] as? String,
                capabilities: (row["capabilities"] as? [Any])?.compactMap { $0 as? String } ?? []
            )
        }
    }

    /// A config answer as Hermes holds it once `provider` is the toolset's
    /// backend (for the web toolset, the backend of `capability`): what a
    /// kept page shows until Hermes answers again.
    static func choosing(_ provider: String, capability: String?, in answer: [String: Any]) -> [String: Any] {
        guard let rows = answer["providers"] as? [Any] else { return answer }
        var answer = answer
        if let capability {
            let row = rows.lazy.compactMap { $0 as? [String: Any] }.first { $0["name"] as? String == provider }
            guard let row, let backend = row["web_backend"] as? String else { return answer }
            // As `serves` tells managed Nous from an own key.
            let viaNous = row["managed_nous_feature"] is String
            switch capability {
            case "search":
                answer["active_search_backend"] = backend
                answer["search_via_nous"] = viaNous
            case "extract":
                answer["active_extract_backend"] = backend
                answer["extract_via_nous"] = viaNous
            default:
                break
            }
        } else {
            answer["active_provider"] = provider
            answer["providers"] = rows.map { value -> Any in
                guard var row = value as? [String: Any] else { return value }
                row["is_active"] = row["name"] as? String == provider
                return row
            }
        }
        return answer
    }

    /// A config answer as Hermes holds it once `key` is saved: set wherever
    /// a backend asks for it.
    static func settingKey(_ key: String, in answer: [String: Any]) -> [String: Any] {
        guard let rows = answer["providers"] as? [Any] else { return answer }
        var answer = answer
        answer["providers"] = rows.map { value -> Any in
            guard var row = value as? [String: Any], let envVars = row["env_vars"] as? [Any] else { return value }
            row["env_vars"] = envVars.map { value -> Any in
                guard var env = value as? [String: Any], env["key"] as? String == key else { return value }
                env["is_set"] = true
                return env
            }
            return row
        }
        return answer
    }

    /// The config as `choosing(_:capability:in:)` makes its answer: what
    /// the page shows once Hermes took the change, kept or not.
    func choosing(_ provider: String, capability: String?) -> ToolsetConfig {
        var config = self
        if let capability {
            guard let row = providers.first(where: { $0.name == provider }), let backend = row.webBackend else { return self }
            let viaNous = row.managedNousFeature != nil
            switch capability {
            case "search":
                config.activeSearchBackend = backend
                config.searchViaNous = viaNous
            case "extract":
                config.activeExtractBackend = backend
                config.extractViaNous = viaNous
            default:
                break
            }
        } else {
            config.activeProvider = provider
            for index in config.providers.indices {
                config.providers[index].isActive = config.providers[index].name == provider
            }
        }
        return config
    }

    /// The config as `settingKey(_:in:)` makes its answer.
    func settingKey(_ key: String) -> ToolsetConfig {
        var config = self
        for provider in config.providers.indices {
            for env in config.providers[provider].envVars.indices where config.providers[provider].envVars[env].key == key {
                config.providers[provider].envVars[env].isSet = true
            }
        }
        return config
    }

    /// Whether `provider` is the one a web search (or extract) call uses
    /// now. Managed Nous and own-key Firecrawl share a backend name, so the
    /// Nous flag tells them apart.
    func serves(_ capability: String, provider: Provider) -> Bool {
        guard let backend = provider.webBackend else { return false }
        switch capability {
        case "search":
            return backend == activeSearchBackend && (provider.managedNousFeature != nil) == searchViaNous
        case "extract":
            return backend == activeExtractBackend && (provider.managedNousFeature != nil) == extractViaNous
        default:
            return false
        }
    }
}

/// The models an image or video backend offers and the one it uses
/// (the plugin's `GET /media-models/{name}`, or Hermes' own
/// `GET /api/tools/toolsets/{name}/models` before plugin 0.198.0).
struct ToolsetModels: Equatable {
    struct Model: Equatable, Identifiable {
        let id: String
        var display: String
        var speed: String
        var strengths: String
        var price: String

        /// Speed and price on one line, whichever the backend gives.
        var facts: String {
            [speed, price].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    /// The env var on the host that the backend takes over the pick.
    struct Override: Equatable {
        let env: String
        let model: String
    }

    /// The toolsets whose backends have a model to pick.
    static let toolsets: Set<String> = ["image_gen", "video_gen"]

    var hasModels: Bool
    var plugin: String?
    var models: [Model]
    var current: String?
    var defaultModel: String?
    var override: Override?

    init(_ dict: [String: Any]) {
        plugin = dict["plugin"] as? String
        current = dict["current"] as? String
        defaultModel = dict["default"] as? String
        models = (dict["models"] as? [Any] ?? []).compactMap { value in
            guard let row = value as? [String: Any], let id = row["id"] as? String, !id.isEmpty else { return nil }
            let display = (row["display"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            return Model(
                id: id,
                display: display,
                speed: row["speed"] as? String ?? "",
                strengths: row["strengths"] as? String ?? "",
                price: row["price"] as? String ?? ""
            )
        }
        hasModels = (dict["has_models"] as? Bool ?? false) && !models.isEmpty
        if let override = dict["override"] as? [String: Any],
           let env = override["env"] as? String, let model = override["model"] as? String {
            self.override = Override(env: env, model: model)
        }
    }

    /// The answer as Hermes holds it once `model` is picked.
    static func choosing(_ model: String, in answer: [String: Any]) -> [String: Any] {
        var answer = answer
        answer["current"] = model
        return answer
    }
}

/// Where the terminal tool runs (`GET /api/tools/terminal/backends`).
struct TerminalBackendOption: Equatable, Identifiable {
    var id: String { name }
    let name: String
    var label: String
    var description: String
    var active: Bool
    /// ready, needs_setup or unavailable.
    var status: String
    var detail: String?

    /// A backends answer as Hermes holds it once the terminal runs on
    /// `backend`: what a kept page shows until Hermes answers again.
    static func choosing(_ backend: String, in answer: [String: Any]) -> [String: Any] {
        guard let rows = answer["backends"] as? [Any] else { return answer }
        var answer = answer
        answer["backends"] = rows.map { value -> Any in
            guard var row = value as? [String: Any] else { return value }
            row["active"] = row["name"] as? String == backend
            return row
        }
        return answer
    }

    /// The backends as `choosing(_:in:)` makes their answer.
    static func choosing(_ backend: String, in options: [TerminalBackendOption]) -> [TerminalBackendOption] {
        options.map { option in
            var option = option
            option.active = option.name == backend
            return option
        }
    }

    static func list(from response: [String: Any]) -> [TerminalBackendOption] {
        (response["backends"] as? [Any] ?? []).compactMap { value in
            guard let row = value as? [String: Any], let name = row["name"] as? String else { return nil }
            return TerminalBackendOption(
                name: name,
                label: (row["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name,
                description: row["description"] as? String ?? "",
                active: row["active"] as? Bool ?? false,
                status: row["status"] as? String ?? "",
                detail: (row["detail"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            )
        }
    }
}

// MARK: - Connectors (MCP servers)

/// An MCP server in the profile's config (`GET /api/mcp/servers`).
struct ConnectorServer: Equatable, Identifiable, Codable {
    var id: String { name }
    let name: String
    /// http, stdio or unknown.
    var transport: String
    var url: String?
    var command: String?
    var args: [String] = []
    /// oauth, header, or nil.
    var auth: String?
    var enabled: Bool
    /// A plugin's server: shown, never changed from here (Hermes answers 409).
    var plugin: String?

    /// The copy kept on the phone (#1533) leaves out the command's
    /// arguments, which can hold a key, and keeps how the server signs in
    /// under a name the kept answers' filter doesn't take for a
    /// credential's.
    private enum CodingKeys: String, CodingKey {
        case name, transport, url, command, enabled, plugin
        case auth = "sign_in"
    }

    var isFromPlugin: Bool { plugin != nil }

    /// The copy kept on the phone: its address cut to scheme, host and
    /// port, as its path or query can hold a key (`/sse/<token>`), as its
    /// command's arguments can. Hermes' answer brings the rest.
    var keptCopy: ConnectorServer {
        var copy = self
        copy.url = url.flatMap(Self.origin)
        return copy
    }

    static func origin(of address: String) -> String? {
        guard var parts = URLComponents(string: address), parts.host != nil else { return nil }
        parts.user = nil
        parts.password = nil
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        return parts.string
    }

    /// OAuth sign-in applies to a URL server that doesn't send its own
    /// Authorization header, as Hermes' `/auth` route requires.
    var canSignIn: Bool { transport == "http" && url != nil && auth != "header" && !isFromPlugin }

    static func list(from response: [String: Any]) -> [ConnectorServer] {
        (response["servers"] as? [Any] ?? []).compactMap { value in
            guard let row = value as? [String: Any], let name = row["name"] as? String else { return nil }
            let plugin = (row["source"] as? String) == "plugin" ? ((row["plugin"] as? String) ?? "") : nil
            return ConnectorServer(
                name: name,
                transport: row["transport"] as? String ?? "unknown",
                url: (row["url"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                command: (row["command"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                // A number argument shows as written (--port 8080), not dropped.
                args: (row["args"] as? [Any])?.map(argumentText) ?? [],
                auth: (row["auth"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                enabled: row["enabled"] as? Bool ?? true,
                plugin: plugin
            )
        }
    }

    /// An argument as written: a number as its digits, true/false as words
    /// (a JSON boolean would otherwise print as 1 or 0).
    static func argumentText(_ value: Any) -> String {
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue
        }
        if value is NSNull { return "" }
        return "\(value)"
    }

    /// A row for a server just saved, made from its entry when the list
    /// couldn't be read again. The PUT replaced the whole entry, so what it
    /// leaves out is the default (no sign-in, on); only a transport the entry
    /// can't show comes from the row it replaces.
    static func saved(name: String, entry: [String: Any], replacing before: ConnectorServer?) -> ConnectorServer {
        let url = (entry["url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let command = (entry["command"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return ConnectorServer(
            name: name,
            transport: url != nil ? "http" : (command != nil ? "stdio" : (before?.transport ?? "unknown")),
            url: url,
            command: command,
            args: (entry["args"] as? [Any])?.map(argumentText) ?? [],
            auth: (entry["auth"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? ((entry["headers"] as? [String: Any])?.keys.contains { $0.lowercased() == "authorization" } == true ? "header" : nil),
            enabled: entry["enabled"] as? Bool ?? true,
            plugin: nil
        )
    }
}

/// An entry of Hermes' MCP catalog (`GET /api/mcp/catalog`). Kept on the
/// phone as Conduit's own JSON (#1533), whose `authType` the kept answers'
/// filter keeps, as it wouldn't Hermes' `auth_type`. Its command and
/// arguments are kept too: they're the catalog's template, the same on
/// every Hermes, and the keys an install asks for (`requiredEnv`) go to
/// Hermes in the install's body, never into them.
struct ConnectorCatalogEntry: Equatable, Identifiable, Codable {
    struct EnvField: Equatable, Identifiable, Codable {
        var id: String { name }
        let name: String
        var prompt: String
        var required: Bool
    }

    var id: String { name }
    let name: String
    var description: String
    var transport: String
    /// none, api_key or oauth.
    var authType: String
    var requiredEnv: [EnvField]
    var url: String?
    var command: String?
    var args: [String]
    var needsInstall: Bool
    var installed: Bool

    static func list(from response: [String: Any]) -> [ConnectorCatalogEntry] {
        (response["entries"] as? [Any] ?? []).compactMap { value in
            guard let row = value as? [String: Any], let name = row["name"] as? String else { return nil }
            let env: [EnvField] = (row["required_env"] as? [Any] ?? []).compactMap { value in
                guard let field = value as? [String: Any], let name = field["name"] as? String else { return nil }
                return EnvField(
                    name: name,
                    prompt: (field["prompt"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name,
                    required: field["required"] as? Bool ?? true
                )
            }
            return ConnectorCatalogEntry(
                name: name,
                description: row["description"] as? String ?? "",
                transport: row["transport"] as? String ?? "",
                authType: row["auth_type"] as? String ?? "none",
                requiredEnv: env,
                url: (row["url"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                command: (row["command"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                // A number argument shows as written (--port 8080), not dropped.
                args: (row["args"] as? [Any])?.map(ConnectorServer.argumentText) ?? [],
                needsInstall: row["needs_install"] as? Bool ?? false,
                installed: row["installed"] as? Bool ?? false
            )
        }
    }
}

/// What a test connection to a server found
/// (`POST /api/mcp/servers/{name}/test`).
struct ConnectorProbe: Equatable {
    struct Tool: Equatable, Identifiable {
        var id: String { name }
        let name: String
        var description: String
    }

    var ok: Bool
    var error: String?
    var tools: [Tool]
    var checkedAt: Date

    init(_ dict: [String: Any], checkedAt: Date = Date()) {
        ok = dict["ok"] as? Bool ?? false
        error = (dict["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        tools = (dict["tools"] as? [Any] ?? []).compactMap { value in
            guard let row = value as? [String: Any], let name = row["name"] as? String else { return nil }
            return Tool(name: name, description: row["description"] as? String ?? "")
        }
        self.checkedAt = checkedAt
    }

    init(failure: String, checkedAt: Date = Date()) {
        ok = false
        error = failure
        tools = []
        self.checkedAt = checkedAt
    }
}

/// A server's state on the Connectors list, as Hermes Desktop words it.
enum ConnectorState: Equatable {
    case off
    case checking
    case unknown
    case on(tools: Int)
    case needsSignIn
    case failed(String)

    /// An auth-shaped probe error means a sign-in, not a broken server.
    static func of(_ server: ConnectorServer, probe: ConnectorProbe?, probing: Bool) -> ConnectorState {
        guard server.enabled else { return .off }
        if probing { return .checking }
        guard let probe else { return .unknown }
        if probe.ok { return .on(tools: probe.tools.count) }
        let error = probe.error ?? ""
        if error.range(of: "401|unauthori[sz]ed|forbidden|invalid token|authentication|oauth", options: [.regularExpression, .caseInsensitive]) != nil {
            return .needsSignIn
        }
        return .failed(error)
    }
}

enum ConnectorGrouping {
    struct Groups: Equatable {
        var connected: [ConnectorServer]
        var available: [ConnectorCatalogEntry]
        var off: [ConnectorServer]
    }

    /// Connected (any server that's on, broken ones first), Available
    /// (catalog entries this profile hasn't installed), Turned off.
    static func groups(
        servers: [ConnectorServer],
        catalog: [ConnectorCatalogEntry],
        states: [String: ConnectorState],
        query: String
    ) -> Groups {
        func matches(_ text: String...) -> Bool {
            query.isEmpty || text.contains { $0.localizedCaseInsensitiveContains(query) }
        }
        func rank(_ server: ConnectorServer) -> Int {
            switch states[server.name] ?? .unknown {
            case .failed: return 0
            case .needsSignIn: return 1
            case .unknown: return 2
            case .checking: return 3
            case .on: return 4
            case .off: return 5
            }
        }
        let byName: (ConnectorServer, ConnectorServer) -> Bool = {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        let visible = servers.filter { matches($0.name, $0.url ?? "", $0.command ?? "", $0.plugin ?? "") }
        let configured = Set(servers.map(\.name))
        return Groups(
            connected: visible.filter(\.enabled).sorted { rank($0) != rank($1) ? rank($0) < rank($1) : byName($0, $1) },
            available: catalog
                .filter { !$0.installed && !configured.contains($0.name) && matches($0.name, $0.description) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
            off: visible.filter { !$0.enabled }.sorted(by: byName)
        )
    }
}

// MARK: - Plugins

/// An agent plugin installed for the profile (`GET /api/dashboard/plugins/hub`).
struct AgentPluginRow: Equatable, Identifiable {
    var id: String { name }
    let name: String
    var version: String?
    var description: String
    /// bundled, user, git, project or entrypoint.
    var source: String
    /// enabled, disabled or inactive.
    var runtimeStatus: String
    var canRemove: Bool
    var canUpdateGit: Bool
    /// The plugin's folder; its last component is the name Hermes' update
    /// and remove routes look the plugin up by.
    var path: String?
    var authRequired: Bool
    var authCommand: String?

    var isEnabled: Bool { runtimeStatus == "enabled" }

    /// The folder name the update and remove routes take.
    var folderName: String {
        guard let path, let last = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last, !last.isEmpty else { return name }
        return String(last)
    }

    /// Conduit's own plugin, under its manifest name or the folder it was
    /// cloned into.
    static let conduitPluginNames: Set<String> = ["conduit_push", "hermes-conduit-notifier"]
    var isConduitPlugin: Bool { Self.conduitPluginNames.contains(name) || Self.conduitPluginNames.contains(folderName) }

    /// User-installed plugins (from Git or the catalog) can be updated.
    var canUpdate: Bool { canUpdateGit || canRemove }

    /// Hermes Desktop's filter: bundled plugins stay out except the two a
    /// person turns on themselves, and provider/platform plumbing stays out.
    static let listedBundled: Set<String> = ["disk-cleanup", "security-guidance"]
    static let hiddenPrefixes = ["dashboard_auth/", "model-providers/", "platforms/"]

    var isListed: Bool {
        if Self.hiddenPrefixes.contains(where: { name.hasPrefix($0) }) { return false }
        return source != "bundled" || Self.listedBundled.contains(name)
    }

    static func list(from response: [String: Any]) -> [AgentPluginRow] {
        (response["plugins"] as? [Any] ?? []).compactMap { value in
            guard let row = value as? [String: Any], let name = row["name"] as? String else { return nil }
            return AgentPluginRow(
                name: name,
                version: (row["version"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                description: row["description"] as? String ?? "",
                source: row["source"] as? String ?? "",
                runtimeStatus: row["runtime_status"] as? String ?? "inactive",
                canRemove: row["can_remove"] as? Bool ?? false,
                canUpdateGit: row["can_update_git"] as? Bool ?? false,
                path: row["path"] as? String,
                authRequired: row["auth_required"] as? Bool ?? false,
                authCommand: (row["auth_command"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            )
        }
        .filter(\.isListed)
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

/// An entry of Hermes' curated plugin catalog
/// (`GET /api/dashboard/plugins/catalog`).
struct PluginCatalogEntry: Equatable, Identifiable {
    var id: String { name }
    let name: String
    var title: String?
    var description: String
    /// official (bundled reads as it), verified or community.
    var tier: String
    var capabilitySummary: String
    var installed: Bool
    var updateAvailable: Bool
    var maintainer: String = ""
    var category: String = ""
    var version: String = ""
    var repo: String = ""
    var docsURL: URL?
    /// The card's picture and the page's gallery: GitHub-hosted https
    /// addresses only, as Hermes' catalog allows.
    var imageURL: URL?
    var screenshotURLs: [URL] = []
    var tools: [String] = []
    var hooks: [String] = []
    var middleware: [String] = []
    /// Keys it needs set before it works.
    var requiresEnv: [String] = []
    var platforms: [String] = []
    var knownIssues: [String] = []

    var displayName: String { title ?? name }

    /// The source repository, a web address only.
    var repoURL: URL? { PluginCatalogEntry.webURL(repo) }

    static func list(from response: [String: Any]) -> [PluginCatalogEntry] {
        (response["entries"] as? [Any] ?? []).compactMap { value in
            guard let row = value as? [String: Any], let name = row["name"] as? String else { return nil }
            let caps = row["capabilities"] as? [String: Any] ?? [:]
            return PluginCatalogEntry(
                name: name,
                title: (row["title"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                description: row["description"] as? String ?? "",
                tier: row["tier"] as? String ?? "community",
                capabilitySummary: row["capability_summary"] as? String ?? "",
                installed: row["installed"] as? Bool ?? false,
                updateAvailable: row["update_available"] as? Bool ?? false,
                maintainer: row["maintainer"] as? String ?? "",
                category: row["category"] as? String ?? "",
                version: row["version"] as? String ?? "",
                repo: row["repo"] as? String ?? "",
                docsURL: webURL(row["docs_url"] as? String ?? ""),
                imageURL: imageURL(row["image"] as? String ?? ""),
                screenshotURLs: strings(row["screenshots"]).compactMap(imageURL),
                tools: strings(caps["provides_tools"]),
                hooks: strings(caps["provides_hooks"]),
                middleware: strings(caps["provides_middleware"]),
                requiresEnv: strings(caps["requires_env"]),
                platforms: strings(row["platforms"]),
                knownIssues: strings(row["known_issues"])
            )
        }
    }

    private static func strings(_ value: Any?) -> [String] {
        (value as? [Any] ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty }
    }

    /// An https address on GitHub's hosts, as Hermes' catalog check and
    /// Desktop's browser allow, else nothing.
    static func imageURL(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return nil }
        return host == "raw.githubusercontent.com" || host == "github.com" || host.hasSuffix(".githubusercontent.com") ? url : nil
    }

    static func webURL(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host != nil else { return nil }
        return url
    }

    /// The tier as the catalog's trust order reads it.
    var normalizedTier: String {
        switch tier {
        case "official", "bundled": return "official"
        case "verified": return "verified"
        default: return "community"
        }
    }

    /// The catalog entry an installed plugin came from, matched by name or
    /// folder (the catalog name is often the repository's, not the
    /// manifest's).
    /// The profile's install record names it, when it has one.
    static func entry(for plugin: AgentPluginRow, in catalog: [PluginCatalogEntry], records: PluginProfileRecords? = nil) -> PluginCatalogEntry? {
        if let recorded = records?.source[plugin.name] ?? records?.source[plugin.folderName] {
            return catalog.first { $0.name == recorded }
        }
        return catalog.first { isSource(named: $0.name, installed: $0.installed, of: plugin) }
    }

    /// Whether an entry, by its name and installed flag, is the one an
    /// installed plugin came from (`entry(for:in:)`'s rule).
    static func isSource(named name: String, installed: Bool, of plugin: AgentPluginRow) -> Bool {
        installed && (name == plugin.name || name == plugin.folderName)
    }
}

/// What one bot has from the plugin catalog, read from its own plugin list
/// (`plugins.manage` `list`, its profile's plugins folder). Hermes' catalog
/// marks what the dashboard's own (default) profile has, so every bot's
/// installed and update marks come from here: each row names the catalog
/// entry it came from (`catalog_name`, its install record) and whether that
/// entry has moved past it (`update_available`). A plugin without a record
/// counts by its name and folder, as Hermes matches one.
struct PluginProfileRecords: Equatable {
    /// Catalog names, plugin names and folders the profile has.
    var have: Set<String> = []
    /// Catalog names whose pin moved past the profile's install.
    var updates: Set<String> = []
    /// An installed plugin's catalog name, by its name or folder.
    var source: [String: String] = [:]
    /// The key Hermes switches a plugin by (names collide across category
    /// folders), by its name or folder.
    var keys: [String: String] = [:]
    /// Each row as an installed plugin, for one the dashboard's list (kept
    /// for a few seconds) doesn't show yet.
    var rows: [AgentPluginRow] = []

    init() {}

    /// Nil for an answer with no list.
    init?(_ answer: [String: Any]) {
        guard let list = answer["plugins"] as? [Any] else { return nil }
        for case let row as [String: Any] in list {
            guard let name = row["name"] as? String, !name.isEmpty else { continue }
            let key = (row["key"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let dir = row["install_dir"] as? String ?? ""
            let folder = dir.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
            let names = [name, key, folder].compactMap { $0 }
            have.formUnion(names)
            for alias in [name, folder].compactMap({ $0 }) where key != nil { keys[alias] = key }
            if let catalog = (row["catalog_name"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) {
                have.insert(catalog)
                if row["update_available"] as? Bool == true { updates.insert(catalog) }
                for alias in names { source[alias] = catalog }
            }
            let source = row["source"] as? String ?? ""
            rows.append(AgentPluginRow(
                name: name,
                version: (row["version"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                description: row["description"] as? String ?? "",
                source: source,
                runtimeStatus: row["status"] as? String ?? "inactive",
                canRemove: source == "user" || source == "git",
                canUpdateGit: false,
                path: dir.isEmpty ? nil : dir,
                authRequired: false,
                authCommand: nil
            ))
        }
    }

    /// What a profile has before its list answers: the catalog's own marks
    /// on the default profile, else what its installed plugins are called.
    static func fallback(profile: String, installed: [AgentPluginRow]) -> PluginProfileRecords? {
        guard profile != "default" else { return nil }
        var records = PluginProfileRecords()
        for plugin in installed {
            records.have.insert(plugin.name)
            records.have.insert(plugin.folderName)
        }
        return records
    }

    /// Without a plugin just removed, and the catalog entry it came from.
    mutating func forget(_ plugin: AgentPluginRow, source: String?) {
        let aliases = [plugin.name, plugin.folderName, keys[plugin.name], source].compactMap { $0 }
        have.subtract(aliases)
        if let source { updates.remove(source) }
        rows.removeAll { $0.name == plugin.name }
    }

    /// The catalog with this profile's installed and update marks.
    func marking(_ catalog: [PluginCatalogEntry]) -> [PluginCatalogEntry] {
        catalog.map { entry in
            var entry = entry
            entry.installed = have.contains(entry.name)
            entry.updateAvailable = entry.installed && updates.contains(entry.name)
            return entry
        }
    }
}

/// The Plugins tab's rows for a search, shared with the other tabs' match
/// counts.
enum CapabilityPluginFilter {
    static func installed(_ plugins: [AgentPluginRow], query: String) -> [AgentPluginRow] {
        plugins.filter { plugin in
            query.isEmpty
                || plugin.name.localizedCaseInsensitiveContains(query)
                || plugin.description.localizedCaseInsensitiveContains(query)
        }
    }

    /// Not installed yet, official entries first, then A-Z.
    static func catalog(_ catalog: [PluginCatalogEntry], query: String) -> [PluginCatalogEntry] {
        catalog
            .filter { !$0.installed }
            .filter { entry in
                query.isEmpty
                    || entry.displayName.localizedCaseInsensitiveContains(query)
                    || entry.description.localizedCaseInsensitiveContains(query)
            }
            .sorted { lhs, rhs in
                let left = tierRank(lhs), right = tierRank(rhs)
                if left != right { return left < right }
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
    }

    /// The catalog's trust order: official, verified, community.
    static func tierRank(_ entry: PluginCatalogEntry) -> Int {
        switch entry.normalizedTier {
        case "official": return 0
        case "verified": return 1
        default: return 2
        }
    }

    /// The tiers present, in trust order. A selected tier stays listed
    /// when a refresh takes it away, so it can still be cleared.
    static func tiers(in catalog: [PluginCatalogEntry], keeping selected: String? = nil) -> [String] {
        var present = Set(catalog.map(\.normalizedTier))
        if let selected { present.insert(selected) }
        return ["official", "verified", "community"].filter(present.contains)
    }

    /// The categories present, A-Z, a selected one kept as tiers are.
    static func categories(in catalog: [PluginCatalogEntry], keeping selected: String? = nil) -> [String] {
        var present = Set(catalog.map(\.category).filter { !$0.isEmpty })
        if let selected { present.insert(selected) }
        return Array(present).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    /// The Browse page's list: a tier and a category narrow it, and a
    /// search reads the name, what it does, the maintainer, the category
    /// and the tools it adds. Installed entries stay, marked.
    static func browse(_ catalog: [PluginCatalogEntry], query: String, tier: String?, category: String?) -> [PluginCatalogEntry] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog
            .filter { tier == nil || $0.normalizedTier == tier }
            .filter { category == nil || $0.category == category }
            .filter { entry in
                text.isEmpty
                    || entry.displayName.localizedCaseInsensitiveContains(text)
                    || entry.name.localizedCaseInsensitiveContains(text)
                    || entry.description.localizedCaseInsensitiveContains(text)
                    || entry.maintainer.localizedCaseInsensitiveContains(text)
                    || entry.category.localizedCaseInsensitiveContains(text)
                    || entry.tools.contains { $0.localizedCaseInsensitiveContains(text) }
            }
            .sorted { lhs, rhs in
                let left = tierRank(lhs), right = tierRank(rhs)
                if left != right { return left < right }
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
    }

    /// Desktop's curated hero picks (catalog-curation.json), first; then
    /// official entries with a picture. A few, for the shelf.
    static let curatedFeatured = ["claude-subscription-directsdk", "hermes-memory-wiki", "blender", "touchdesigner", "hermes-telegram-business"]

    static func featured(_ catalog: [PluginCatalogEntry], limit: Int = 8) -> [PluginCatalogEntry] {
        var picks: [PluginCatalogEntry] = curatedFeatured.compactMap { name in catalog.first { $0.name == name } }
        for entry in catalog where entry.normalizedTier == "official" && entry.imageURL != nil && !picks.contains(where: { $0.name == entry.name }) {
            picks.append(entry)
        }
        return Array(picks.prefix(limit))
    }
}

/// How many rows a search finds on each Skills & tools tab, so the search
/// covers all four: the other tabs' finds show under the tab picker.
enum CapabilitySearchCounts {
    struct Sources: Equatable {
        var skills: [CapabilitySkill] = []
        var officialSkills: [OfficialSkill] = []
        var toolsets: [CapabilityToolset] = []
        var servers: [ConnectorServer] = []
        var connectorCatalog: [ConnectorCatalogEntry] = []
        var plugins: [AgentPluginRow] = []
        var pluginCatalog: [PluginCatalogEntry] = []
    }

    /// Each tab's matches, as that tab lists them. Empty for no query.
    static func counts(query: String, in sources: Sources) -> [CapabilitiesTab: Int] {
        guard !query.isEmpty else { return [:] }
        let skills = sources.skills.filter { CapabilitySkillOrdering.matches($0, query: query) }.count
            + CapabilitySkillOrdering.available(
                sources.officialSkills,
                installedNames: Set(sources.skills.map(\.name)),
                query: query
            ).count
        let tools = sources.toolsets.filter {
            CapabilityToolsetOrdering.isVisible($0) && CapabilityToolsetOrdering.matches($0, query: query)
        }.count
        let groups = ConnectorGrouping.groups(
            servers: sources.servers,
            catalog: sources.connectorCatalog,
            states: [:],
            query: query
        )
        let connectors = groups.connected.count + groups.available.count + groups.off.count
        let plugins = CapabilityPluginFilter.installed(sources.plugins, query: query).count
            + CapabilityPluginFilter.catalog(sources.pluginCatalog, query: query).count
        return [.skills: skills, .tools: tools, .connectors: connectors, .plugins: plugins]
    }
}

// MARK: - Background actions

/// Hermes runs installs as background CLI actions; their status is polled
/// at `GET /api/actions/{name}/status`.
struct HermesActionStatus: Equatable {
    var running: Bool
    var exitCode: Int?
    var lines: [String]

    init(_ dict: [String: Any]) {
        running = dict["running"] as? Bool ?? false
        exitCode = dict["exit_code"] as? Int
        lines = (dict["lines"] as? [Any])?.compactMap { $0 as? String } ?? []
    }

    var succeeded: Bool { !running && exitCode == 0 }

    /// The last meaningful line of the log, shown when the action failed.
    var failureReason: String? {
        lines.reversed()
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && !$0.hasPrefix("===") }
    }
}

enum CapabilityInstallState: Equatable {
    case running
    case failed(String)
}

// MARK: - Editing a server

/// One MCP server's entry in the profile's `mcp_servers` (config.yaml), being
/// edited (#1570). The form's fields and the JSON are two views of the same
/// entry: the form changes only the name, address, command and arguments,
/// and every other key (headers, env, tools, timeouts) is kept as written.
/// Keys Hermes saved for the server stay in .env; the entry holds only their
/// `${NAME}` references, since the config is read without expanding them.
struct ConnectorServerEdit {
    enum Problem: LocalizedError, Equatable {
        case noName
        case nameTaken(String)
        case noTarget
        case notAnObject
        case invalidJSON
        case gone(String)
        case changedOnHost(String)
        case noToken

        var message: String {
            switch self {
            case .noName: return AppLocalization.string("Give the server a name.", table: .bots)
            case .nameTaken(let name): return AppLocalization.string("Another server is already called \(name).", table: .bots)
            case .noTarget: return AppLocalization.string("Give the server an address or a command.", table: .bots)
            case .notAnObject: return AppLocalization.string("Write the server as one JSON object, such as {\"url\": \"https://…\"}.", table: .bots)
            case .invalidJSON: return AppLocalization.string("That isn't valid JSON.", table: .bots)
            case .gone(let name): return AppLocalization.string("\(name) isn't in this profile's config anymore.", table: .bots)
            case .changedOnHost(let name): return AppLocalization.string("\(name) changed on your host while you were editing. Close this and edit it again.", table: .bots)
            case .noToken: return AppLocalization.string("Paste the server's token, or choose another way to sign in.", table: .bots)
            }
        }

        var errorDescription: String? { message }
    }

    /// How a new server reached by address signs in (Hermes' `auth`).
    enum SignIn: String, CaseIterable, Identifiable {
        case none
        /// A bearer token, which Hermes keeps in the profile's .env.
        case token
        /// OAuth, signed in from the server's page once it's added.
        case oauth

        var id: String { rawValue }
    }

    /// Empty for a server being added.
    let originalName: String
    /// The entry as it was read, to tell whether the host changed it since.
    let loaded: [String: Any]
    var name: String
    var url: String
    var command: String
    /// One argument per line.
    var arguments: String
    var json: String
    /// A new server's way of signing in; an existing one keeps its own.
    var signIn: SignIn = .none
    /// A new server's bearer token, sent once for Hermes to keep in the
    /// profile's .env; the config gets only a reference to it.
    var token = ""
    /// A server reached by address, rather than a command the host runs.
    /// Only a new server's form can change it; an existing one's JSON can.
    private(set) var isRemote: Bool
    private var entry: [String: Any]
    /// The arguments as the form last showed them: untouched, the entry's
    /// own (numbers stay numbers).
    private var shownArguments: String

    init(name: String, entry: [String: Any]) {
        originalName = name
        loaded = entry
        self.name = name
        self.entry = entry
        isRemote = Self.reachedByAddress(entry)
        url = entry["url"] as? String ?? ""
        command = entry["command"] as? String ?? ""
        arguments = Self.argumentLines(entry)
        shownArguments = arguments
        json = Self.pretty(entry)
    }

    /// A server to add, typed in rather than taken from the catalog:
    /// blank, and reached by address until the form says otherwise.
    static func newServer() -> ConnectorServerEdit {
        ConnectorServerEdit(name: "", entry: [:])
    }

    var isNew: Bool { originalName.isEmpty }

    /// A new server's form switches between an address and a command.
    mutating func setReachedByAddress(_ remote: Bool) {
        guard isNew else { return }
        isRemote = remote
    }

    private static func reachedByAddress(_ entry: [String: Any]) -> Bool {
        entry["url"] != nil || entry["command"] == nil
    }

    /// A number argument, not true/false.
    private static func isNumber(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) != CFBooleanGetTypeID()
    }

    /// The typed text as a whole number when it reads back exactly as typed
    /// ("9090", not "007", "1.10" or "1e3", which stay text).
    private static func wholeNumber(_ typed: String) -> Int? {
        guard let whole = Int(typed), String(whole) == typed else { return nil }
        return whole
    }

    private static func argumentLines(_ entry: [String: Any]) -> String {
        (entry["args"] as? [Any] ?? []).map(ConnectorServer.argumentText).joined(separator: "\n")
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The entry with the form's fields written in, every other key kept.
    /// A new server's form may be half filled when it moves to the JSON.
    func formEntry(requiringTarget: Bool = true) throws -> [String: Any] {
        var next = entry
        if isNew {
            // One way to reach it, as Hermes asks: the other's keys go.
            if isRemote {
                next.removeValue(forKey: "command")
                next.removeValue(forKey: "args")
                if signIn == .oauth {
                    next["auth"] = "oauth"
                } else if next["auth"] as? String == "oauth" {
                    next.removeValue(forKey: "auth")
                }
            } else {
                next.removeValue(forKey: "url")
                if next["auth"] as? String == "oauth" { next.removeValue(forKey: "auth") }
            }
        }
        if isRemote {
            let address = url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.isEmpty || !requiringTarget else { throw Problem.noTarget }
            next["url"] = address
        } else {
            let program = command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !program.isEmpty || !requiringTarget else { throw Problem.noTarget }
            next["command"] = program
            guard arguments != shownArguments else { return next }
            next["args"] = Self.editedArguments(arguments, original: entry["args"] as? [Any] ?? [])
            if (next["args"] as? [Any])?.isEmpty == true && entry["args"] == nil {
                next.removeValue(forKey: "args")
            }
        }
        return next
    }

    /// The arguments typed, one per line, walked against the original ones
    /// in order. A line left exactly as it was keeps its own value (a number
    /// stays a number, an empty or spaced argument stays as it is), each
    /// original used once, also when lines moved. A line typed over an
    /// original keeps a number a number when it's a whole number written
    /// plainly (8080 to 9090; "007" or "1.10" stay text). An added line is
    /// the text typed, trimmed, and a blank one is dropped.
    private static func editedArguments(_ text: String, original: [Any]) -> [Any] {
        let lines = text.components(separatedBy: .newlines)
        let shown = original.map(ConnectorServer.argumentText)
        var used = Set<Int>()
        var next = 0
        var args: [Any] = []
        func skipUsed() { while used.contains(next) { next += 1 } }
        for (row, line) in lines.enumerated() {
            skipUsed()
            // Left as it was, here or further on (the lines between deleted),
            // or moved from earlier.
            if let at = shown.indices.first(where: { $0 >= next && !used.contains($0) && shown[$0] == line })
                ?? shown.indices.first(where: { !used.contains($0) && shown[$0] == line }) {
                used.insert(at)
                args.append(original[at])
                if at >= next { next = at + 1 }
                continue
            }
            let typed = line.trimmingCharacters(in: .whitespaces)
            guard !typed.isEmpty else { continue }
            // Typed over the next original, unless that one still comes later
            // as it was (then this line was added).
            let later = lines[(row + 1)...]
            if next < original.count, !later.contains(shown[next]) {
                let replaced = original[next]
                used.insert(next)
                next += 1
                if isNumber(replaced), let whole = wholeNumber(typed) {
                    args.append(whole)
                    continue
                }
            }
            args.append(typed)
        }
        return args
    }

    /// The JSON as an entry: one object with an address or a command. A
    /// new server's JSON may go back to the form before it has either.
    func jsonEntry(requiringTarget: Bool = true) throws -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            throw Problem.invalidJSON
        }
        guard let object = parsed as? [String: Any] else { throw Problem.notAnObject }
        let hasURL = !((object["url"] as? String) ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        let hasCommand = !((object["command"] as? String) ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        guard hasURL || hasCommand || !requiringTarget else { throw Problem.noTarget }
        return object
    }

    /// Moving from the form to the JSON: the JSON shows the form's changes.
    mutating func showJSON() throws {
        let next = try formEntry(requiringTarget: !isNew)
        entry = next
        json = Self.pretty(next)
    }

    /// Moving from the JSON to the form: the form shows what the JSON says.
    mutating func showForm() throws {
        let next = try jsonEntry(requiringTarget: !isNew)
        entry = next
        // The JSON may have moved it between an address and a command.
        isRemote = Self.reachedByAddress(next)
        if isNew {
            if next["auth"] as? String == "oauth" {
                signIn = .oauth
            } else if signIn == .oauth {
                signIn = .none
            }
        }
        url = next["url"] as? String ?? ""
        command = next["command"] as? String ?? ""
        arguments = Self.argumentLines(next)
        shownArguments = arguments
        json = Self.pretty(next)
    }

    /// Re-indents the JSON, when it parses.
    mutating func formatJSON() throws {
        json = Self.pretty(try jsonEntry(requiringTarget: !isNew))
    }

    /// The name and entry to save, from the form or the JSON.
    func saved(fromJSON: Bool) throws -> (name: String, entry: [String: Any]) {
        guard !trimmedName.isEmpty else { throw Problem.noName }
        return (trimmedName, fromJSON ? try jsonEntry() : try formEntry())
    }

    /// A new server's name, entry and bearer token, from the form or the
    /// JSON. The token goes only from the form, for a server reached by
    /// address that signs in with one; the JSON's headers are saved as
    /// written.
    func added(fromJSON: Bool) throws -> (name: String, entry: [String: Any], bearerToken: String?) {
        let saved = try saved(fromJSON: fromJSON)
        guard !fromJSON, isRemote, signIn == .token else { return (saved.name, saved.entry, nil) }
        let typed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { throw Problem.noToken }
        return (saved.name, saved.entry, typed)
    }

    /// Whether saving signs an OAuth server out: Hermes keeps its tokens
    /// under the server's name.
    func renameSignsOut(auth: String?) -> Bool {
        auth == "oauth" && trimmedName != originalName && !trimmedName.isEmpty
    }

    /// The whole `mcp_servers` map with `original` replaced by `name`'s
    /// entry, read fresh just before saving: Hermes replaces the map as a
    /// whole (`PUT /api/mcp/servers`), so every other server goes back as
    /// it was on the host.
    static func replacing(
        in servers: [String: Any],
        original: String,
        loaded: [String: Any],
        name: String,
        entry: [String: Any]
    ) throws -> [String: Any] {
        guard let current = servers[original] as? [String: Any] else { throw Problem.gone(original) }
        // Written back whole, so a change the host made meanwhile would be
        // undone: refused instead.
        guard pretty(current) == pretty(loaded) else { throw Problem.changedOnHost(original) }
        if name != original, servers[name] != nil { throw Problem.nameTaken(name) }
        var next = servers
        next.removeValue(forKey: original)
        next[name] = entry
        return next
    }

    static func pretty(_ entry: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(entry),
              let data = try? JSONSerialization.data(
                withJSONObject: entry,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}

/// A capability list's order held while it's on screen (Skills and Tools):
/// newer usage counts move no row under a finger. The hold is taken over the
/// whole list, before a search filters it, so clearing a search brings rows
/// back in their places.
enum CapabilityHeldOrder {
    /// `sorted` in `shownOrder` (by name); rows the hold doesn't name yet
    /// follow, in their own sorted order.
    static func holding<Row>(_ sorted: [Row], name: (Row) -> String, shownOrder: [String]) -> [Row] {
        guard !shownOrder.isEmpty else { return sorted }
        var place: [String: Int] = [:]
        for (index, held) in shownOrder.enumerated() where place[held] == nil { place[held] = index }
        var shown: [(Int, Row)] = []
        var rest: [Row] = []
        for row in sorted {
            if let index = place[name(row)] { shown.append((index, row)) } else { rest.append(row) }
        }
        return shown.sorted { $0.0 < $1.0 }.map(\.1) + rest
    }

    /// The hold with rows it didn't name yet added at the end, in their
    /// sorted order: a toolset or skill that arrives later keeps its place
    /// from then on.
    /// Names that left the list leave the hold, so one that comes back
    /// arrives at the end like any other.
    static func extending(_ shownOrder: [String], with sortedNames: [String]) -> [String] {
        let present = Set(sortedNames)
        var order = shownOrder.filter { present.contains($0) }
        var held = Set(order)
        for name in sortedNames where held.insert(name).inserted { order.append(name) }
        return order
    }
}
