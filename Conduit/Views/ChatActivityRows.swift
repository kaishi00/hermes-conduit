import SwiftUI

/// How one step of a turn looks in the chat (V2): an icon on a faint disc of
/// its color, from the same tool categories as the Live Activity
/// (`HermesToolCategory`). Its words are `ChatStepLabel`'s.
struct ChatStepStyle: Equatable {
    let category: HermesToolCategory
    let symbol: String
    let tint: Color

    init(toolName: String) {
        let category = HermesToolCategory(toolName: toolName)
        self.category = category
        let lowered = toolName.lowercased()
        // Connector tools aren't a Live Activity category (the plugin's
        // list is its twin); in the chat they look like the MCP tools.
        // A Tool Search wrapper still shown runs app or connector calls.
        let picked = Self.phoneTools[lowered] ?? Self.bridgeTools[lowered]
            ?? Self.look(lowered.hasPrefix("connectors__") || ToolSearchBridge.isWrapper(toolName) ? .connector : category)
        symbol = picked.0
        tint = picked.1
    }

    /// Thinking isn't an action: a quiet gray bubble, so the colored tool
    /// steps around it stand out.
    static let thinking = (symbol: "ellipsis.bubble", tint: Color.secondary)

    /// A step row's insets and the gap after its icon.
    static let rowHorizontalPadding: CGFloat = 14
    static let rowVerticalPadding: CGFloat = 10
    static let iconGap: CGFloat = 11

    /// Where an opened row's text starts, under its title: the row's inset,
    /// the icon disc and the gap after it.
    static let contentInset: CGFloat = rowHorizontalPadding + iconSize + iconGap

    static let iconSize: CGFloat = 26
    /// What a worked section's progress notes are marked with.
    static let noteSymbol = "text.bubble"

    /// The transcript's gap between rows (ChatView's stack spacing). The
    /// rows of one run of steps close it to read as one card.
    static let transcriptRowSpacing: CGFloat = 18

    static let cardCornerRadius: CGFloat = 22

    /// Conduit's own phone tools all read as "Using your iPhone"; their
    /// icons tell them apart.
    private static let phoneTools: [String: (String, Color)] = [
        "conduit_calendar": ("calendar", .red),
        "conduit_health": ("heart", .pink),
        "conduit_location": ("location", .conduitAura),
        "conduit_maps": ("map", .conduitSuccess),
        "conduit_contacts": ("person.crop.circle", .secondary),
        "conduit_phone": ("iphone", .secondary),
        "conduit_call_user": ("phone", .conduitSuccess),
        "conduit_call_watch": ("applewatch", .conduitSuccess),
        "conduit_notify": ("bell", .conduitAccent),
        "conduit_present": ("checkmark.bubble", .conduitAccent),
        "conduit_settings": ("gearshape", .secondary),
        // Not the iPhone: the user's computer (Control from Hermes).
        "conduit_user_computer": ("desktopcomputer", .conduitAura),
    ]

    /// Tool Search's own steps: finding tools, then reading about them.
    private static let bridgeTools: [String: (String, Color)] = [
        "tool_search": ("magnifyingglass", .secondary),
        "tool_describe": ("book.closed", .secondary),
    ]

    private static func look(_ category: HermesToolCategory) -> (String, Color) {
        switch category {
        case .tool: ("wrench.and.screwdriver", .secondary)
        case .terminal: ("terminal", .conduitSuccess)
        case .code: ("chevron.left.forwardslash.chevron.right", .conduitSuccess)
        case .files: ("doc.text", .secondary)
        case .web: ("globe", .conduitAura)
        case .browser: ("safari", .conduitAura)
        case .agents: ("person.2", .conduitAccent)
        case .memory: ("brain", .conduitScheduled)
        case .images: ("photo", .conduitVoice)
        case .audio: ("waveform", .conduitVoice)
        case .planning: ("checklist", .conduitAccent)
        case .schedule: ("clock", .conduitScheduled)
        case .messages: ("paperplane", .conduitAura)
        case .skills: ("book", .conduitScheduled)
        case .connector: ("puzzlepiece.extension", .secondary)
        case .phone: ("iphone", .secondary)
        case .home: ("house", .conduitSuccess)
        }
    }

    static func doneKey(_ category: HermesToolCategory) -> String.LocalizationValue {
        switch category {
        case .tool: "Used a tool"
        case .terminal: "Ran a command"
        case .code: "Ran code"
        case .files: "Worked with files"
        case .web: "Searched the web"
        case .browser: "Used the browser"
        case .agents: "Worked with subagents"
        case .memory: "Checked memory"
        case .images: "Worked with images"
        case .audio: "Made audio"
        case .planning: "Updated the plan"
        case .schedule: "Updated a schedule"
        case .messages: "Sent a message"
        case .skills: "Used a skill"
        case .connector: "Used a connector"
        case .phone: "Used your iPhone"
        case .home: "Used your smart home"
        }
    }
}

/// A step's words. Conduit's own phrase when it knows the kind of tool
/// ("Searched the web"); otherwise the name of what was used: the app of an
/// MCP or connector tool ("Used Notion"), the toolset Hermes' catalog puts
/// the tool in ("Used Spotify"), else the tool's own name made readable.
/// "Used a tool" is left for a call with no name at all.
struct ChatStepLabel: Equatable {
    enum Kind: Equatable {
        case category(HermesToolCategory)
        /// What was used, as Hermes or the tool names it (not translated).
        case named(String)
        /// Tool Search's own steps.
        case toolSearch
        case toolDescribe
    }

    let kind: Kind
    /// What an MCP or connector call did there ("create page").
    var action: String?
    /// The catalog's line about the toolset, for the opened row.
    var detail: String?
    /// What an MCP or connector call was about, from its own arguments
    /// (the prompt, query or page it was given).
    var about: String?

    /// The line under the row's words: an MCP or connector call's action and
    /// what it was about ("generate image · a fox in the snow"), so the row
    /// says more than the tool's name.
    var subjectLine: String? {
        guard let action else { return about }
        guard let about, about.caseInsensitiveCompare(action) != .orderedSame else { return action }
        return "\(action) · \(about)"
    }

    init(toolName: String, input: String? = nil, catalog: ToolCatalog = ToolCatalog()) {
        let name = toolName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = name.lowercased()
        switch lowered {
        case "": kind = .category(.tool); return
        case "tool_search": kind = .toolSearch; return
        case "tool_describe": kind = .toolDescribe; return
        default: break
        }
        if ToolSearchBridge.isWrapper(name) {
            // A wrapper still shown is a batch or a connector call: name
            // what it ran.
            let labels = Self.calls(in: input).map { ChatStepLabel(toolName: $0, catalog: catalog) }
            var names: [String] = []
            for label in labels {
                guard let shown = label.shownName, !names.contains(shown) else { continue }
                names.append(shown)
            }
            // Every action it ran, as the subject line ("create page, list issues").
            var actions: [String] = []
            for label in labels {
                guard let done = label.action, !actions.contains(done) else { continue }
                actions.append(done)
            }
            let subject = actions.isEmpty ? nil : actions.prefix(3).joined(separator: ", ")
            if names.count == 1, var only = labels.first(where: { $0.shownName == names[0] }) {
                only.action = subject ?? only.action
                self = only
            } else if !names.isEmpty {
                kind = .named(Array(names.prefix(3)).formatted(.list(type: .and).locale(AppLocalization.formattingLocale)))
                action = subject
            } else if let first = labels.first {
                // Only kinds Conduit has words for: the first one's.
                self = first
            } else {
                kind = .category(.tool)
            }
            return
        }
        if let call = Self.appCall(name) {
            kind = .named(call.app)
            action = call.action.isEmpty ? nil : call.action
            about = ChatStepSubject.argument(from: input)
            return
        }
        // Control from Hermes drives the user's computer, not the iPhone.
        if name.lowercased() == "conduit_user_computer" {
            kind = .named(AppLocalization.string("your computer", table: .chat))
            return
        }
        let category = HermesToolCategory(toolName: name)
        if category != .tool && category != .connector {
            kind = .category(category)
        } else if let entry = catalog.entry(for: name) {
            kind = .named(entry.label)
            detail = entry.description
        } else if category == .connector {
            kind = .category(.connector)
        } else {
            let readable = Self.readableName(name)
            kind = readable.isEmpty ? .category(.tool) : .named(readable)
        }
    }

    /// The live line while this step runs ("Using Spotify").
    var runningTitle: String {
        switch kind {
        case .category(let category): AppLocalization.string(String.LocalizationValue(HermesTurnCopy.toolKey(category)))
        case .named(let name): AppLocalization.string("Using \(name)", table: .chat)
        case .toolSearch: AppLocalization.string("Looking for tools", table: .chat)
        case .toolDescribe: AppLocalization.string("Reading tool details", table: .chat)
        }
    }

    /// The row once the step finished ("Used Spotify").
    var doneTitle: String {
        switch kind {
        case .category(let category): AppLocalization.string(ChatStepStyle.doneKey(category))
        case .named(let name): AppLocalization.string("Used \(name)", table: .chat)
        case .toolSearch: AppLocalization.string("Looked for tools", table: .chat)
        case .toolDescribe: AppLocalization.string("Read tool details", table: .chat)
        }
    }

    private var shownName: String? {
        if case .named(let name) = kind { return name }
        return nil
    }

    /// An MCP tool (`mcp__notion__create_page`) or a connector tool
    /// (`connectors__github__list_issues`): its app and action, the way
    /// Hermes' own tool labels split them.
    static func appCall(_ name: String) -> (app: String, action: String)? {
        let parts = name.components(separatedBy: "__")
        guard parts.count >= 3, ["mcp", "connectors"].contains(parts[0].lowercased()),
              !parts[1].isEmpty else { return nil }
        let app = parts[1]
        var tool = parts[2...].joined(separator: "__")
        // Connector actions often repeat the app ("GITHUB_LIST_ISSUES").
        let prefix = app.replacingOccurrences(of: "-", with: "_").uppercased() + "_"
        if tool.uppercased().hasPrefix(prefix) { tool = String(tool.dropFirst(prefix.count)) }
        let action = tool.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            .split(separator: " ").joined(separator: " ").lowercased()
        return (appTitle(app), action)
    }

    private static let appTitles = [
        "github": "GitHub", "gmail": "Gmail", "googlecalendar": "Google Calendar",
        "googledocs": "Google Docs", "googledrive": "Google Drive", "stripe_mcp": "Stripe",
    ]

    static func appTitle(_ slug: String) -> String {
        appTitles[slug.lowercased()] ?? readableName(slug, capitalizeEveryWord: true)
    }

    /// `crawl4ai_md` → "Crawl4ai md".
    static func readableName(_ name: String, capitalizeEveryWord: Bool = false) -> String {
        let words = name.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            .split(separator: " ").map(String.init)
        return words.enumerated().map { index, word in
            index == 0 || capitalizeEveryWord ? word.prefix(1).uppercased() + word.dropFirst() : word
        }.joined(separator: " ")
    }

    /// The tool names in a `tool_call` envelope (`{"calls": [{name}]}` or
    /// a legacy `{name}`); empty when it isn't readable.
    private static func calls(in input: String?) -> [String] {
        guard let input, input.utf8.count <= ChatStepSubject.parseLimit * 4,
              let data = input.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        var entries: [Any] = []
        switch object["calls"] {
        case let list as [Any]: entries = list
        case let text as String:
            if let data = text.data(using: .utf8), let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] {
                entries = list
            }
        case let one as [String: Any]: entries = [one]
        default: entries = [object]
        }
        return entries.compactMap { ($0 as? [String: Any])?["name"] as? String }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

/// What a step was about, in one line: the search, command, page or file
/// from the tool's arguments ("dinner downtown Asheville"), or the input's
/// first line when it isn't a JSON object.
enum ChatStepSubject {
    private static let preferredKeys = [
        "query", "command", "url", "path", "file_path", "pattern", "goal",
        "prompt", "question", "title", "name", "text", "action", "message",
    ]

    /// Past this, a JSON input isn't parsed: one line of it is shown as is.
    /// Tool output can run to megabytes, and rows render on the main thread.
    static let parseLimit = 4096

    static func line(from input: String?) -> String? {
        guard let input else { return nil }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.utf8.count <= parseLimit,
           trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let value = preferredKeys.lazy.compactMap { object[$0] as? String }.first { !$0.isEmpty }
                ?? object.keys.sorted().lazy.compactMap { object[$0] as? String }.first { !$0.isEmpty }
            return value.flatMap(oneLine)
        }
        return oneLine(trimmed)
    }

    /// What a call was about, from its own arguments only: nil for a JSON
    /// object too large to parse, so a row never shows a raw fragment
    /// (an image call's inline base64) after its action.
    static func argument(from input: String?) -> String? {
        guard let input else { return nil }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), trimmed.utf8.count > parseLimit { return nil }
        return line(from: trimmed)
    }

    private static func oneLine(_ text: String) -> String? {
        let line = String(text.prefix(400))
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }
        return String(line.prefix(200))
    }
}

/// Where a step ran when Hermes ran it on the user's own computer (Run on
/// this computer, Conduit for desktop): its arguments carry
/// `device: "user"`. Hermes' terminal, file and computer_use tools all take
/// it (hermes-agent tools/user_device).
enum ChatStepPlace: Equatable {
    case userComputer
    /// Hermes asked and the step never ran there: the user declined it,
    /// the computer refused it, Execution on this computer was turned off
    /// for the bot, or no computer was connected.
    case notRunOnUserComputer

    /// Hermes' own words for a step that didn't run on the computer
    /// (hermes-agent tools/user_device/dispatch.py). A step that ran and
    /// failed (a read of a missing file) has an error too, without these
    /// words, and keeps its plain mark. Desktop's NOT_RUN reads the same.
    private static let notRunWords = [
        "The user declined to let you ",
        "The user's computer did not allow this action",
        "The user's computer is not connected right now",
        "The user turned off \"Execution on this computer\"",
    ]

    init?(input: String?, output: String?) {
        guard Self.onUserComputer(input) else { return nil }
        self = Self.refused(output) ? .notRunOnUserComputer : .userComputer
    }

    var title: String {
        switch self {
        case .userComputer: AppLocalization.string("On your computer", table: .chat)
        case .notRunOnUserComputer: AppLocalization.string("Not run on your computer", table: .chat)
        }
    }

    static func onUserComputer(_ input: String?) -> Bool {
        guard let input else { return false }
        if let object = jsonObject(input) { return object["device"] as? String == "user" }
        // Only a JSON object too large to parse is read by its text below;
        // one that didn't parse (or isn't JSON) ran nowhere we can name.
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.utf8.count > ChatStepSubject.parseLimit * 4 else { return false }
        // Too large to parse on the main thread (a write_file or patch of a
        // big file): find the key itself. One inside the file's text is
        // escaped (`\"device\"`), so it isn't taken for the call's own.
        // A batch's envelope (`"calls"`) has no device of its own, as when
        // it's small enough to parse: a call inside it doesn't mark the row.
        guard trimmed.range(of: #"(?<!\\)"calls"\s*:"#, options: .regularExpression) == nil else { return false }
        return trimmed.range(of: #"(?<!\\)"device"\s*:\s*"user""#, options: .regularExpression) != nil
    }

    /// Its tools answer `{"success": false, "error": …}`; computer_use
    /// answers `{"error": "<action> failed: …"}`, so the words are looked
    /// for anywhere in the error.
    static func refused(_ output: String?) -> Bool {
        guard let object = jsonObject(output), object["success"] as? Bool != true,
              let error = object["error"] as? String else { return false }
        return notRunWords.contains { error.contains($0) }
    }

    private static func jsonObject(_ text: String?) -> [String: Any]? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.utf8.count <= ChatStepSubject.parseLimit * 4,
              let data = trimmed.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// A step's icon: its symbol in its color on a faint disc of it.
struct ChatStepIcon: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = ChatStepStyle.iconSize

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.16), in: Circle())
            .conduitFixedGlyph()
            .accessibilityHidden(true)
    }
}

/// The quiet card behind the thinking and tool rows: a faint fill and a
/// hairline, like the "Started from this call" block. Off for a row drawn
/// as part of a run's card.
extension View {
    @ViewBuilder
    func chatStepCard(_ isOn: Bool = true) -> some View {
        if isOn {
            // As it grows open, what it opens shows only inside the card.
            clipShape(RoundedRectangle(cornerRadius: ChatStepStyle.cardCornerRadius, style: .continuous))
                .settingsCard(cornerRadius: ChatStepStyle.cardCornerRadius)
        } else {
            self
        }
    }
}

/// The running turn's line, in place of "Working…": the agent's face (the
/// bot's picture or initial inside a Bot Chat, else the profile's) breathing
/// in its glow, what Hermes is doing right now ("Home · Searching the web")
/// and how long the turn has run.
struct ChatWorkingLine: View {
    /// The tool running now, if any.
    let currentToolName: String?
    /// Its input, so a Tool Search batch reads as what it runs.
    var currentToolInput: String? = nil
    /// Its own words for it ("Messaging Atlas…"), else the tool's kind.
    var currentToolTitle: String? = nil
    let isThinking: Bool
    /// When the turn began; nil hides the timer.
    var startedAt: Date?
    /// Another device is getting the reply (it took the chat's stream).
    var repliesElsewhere = false
    /// How far the running tool is, when it or its limit says.
    var bar: ToolStepBar? = nil
    @Environment(\.chatRowState) private var rowState
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var pets = BotPets.shared
    @AppStorage(BotPets.shownKey) private var petsShown = true

    /// The pet's pose: reviewing while Hermes thinks, else at work.
    private var petPose: PetPose {
        if repliesElsewhere { return .idle }
        return PetPose.of(needsYou: false, running: true, thinking: isThinking && currentToolName == nil)
    }

    /// What the bot is saying through its pet (`conduit_pet_say`), while
    /// its pet shows in this line.
    private var petSaid: PetSaidLine? {
        guard petsShown, !repliesElsewhere, let profile = rowState.petProfile,
              pets.pet(for: profile, on: rowState.petDashboard) != nil else { return nil }
        return pets.said(for: profile, on: rowState.petDashboard)
    }

    private var phrase: String {
        if repliesElsewhere { return AppLocalization.string("Replying on another device", table: .chat) }
        // The bot's own line, beside its pet, in place of the step.
        if let petSaid { return petSaid.text }
        if let currentToolTitle { return currentToolTitle }
        if let currentToolName {
            return ChatStepLabel(toolName: currentToolName, input: currentToolInput, catalog: rowState.toolCatalog).runningTitle
        }
        return isThinking ? AppLocalization.string("Thinking") : AppLocalization.string("Working…")
    }

    /// What the orb beside the words shows: the running tool's kind, else
    /// composing while it thinks.
    private var orbState: OrbState {
        if repliesElsewhere { return .connecting }
        if let currentToolName { return ConduitOrb.state(forTool: currentToolName) }
        return isThinking ? .composing : .working
    }

    /// The bar while the line names the step it's for.
    private var shownBar: ToolStepBar? { repliesElsewhere || petSaid != nil ? nil : bar }

    private var spokenPhrase: String {
        [phrase, shownBar?.words(spoken: true)].compactMap { $0 }.joined(separator: ", ")
    }

    /// Counts on its own; this view doesn't re-render each second.
    @ViewBuilder
    private var timer: some View {
        if let startedAt {
            Text(timerInterval: startedAt...Date.distantFuture, countsDown: false)
                .scaledFont(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    var body: some View {
        // The bot's identity inside a Bot Chat, else the workspace profile's.
        let identity = rowState.agentIdentity
        let largeText = dynamicTypeSize.isAccessibilitySize
        // Large text: the words wrap and stack instead of truncating.
        let lineLimit = largeText ? nil : 1 as Int?
        let line = HStack(spacing: 9) {
            // The orb shows the work now, so the face holds still
            // (docs/design/animation-libraries.md, Eric 2026-11-29).
            ConduitAgentMark(
                isActive: false,
                identity: identity,
                glow: rowState.agentGlowTint
            )

            AdaptiveStack(spacing: 9) {
                Text(identity.name)
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(lineLimit)
                    .layoutPriority(1)

                HStack(spacing: 6) {
                    // The bot's pet (petdex), when it has one, in the orb's
                    // place: running at work, reviewing while it thinks.
                    if petsShown, let profile = rowState.petProfile, pets.pet(for: profile, on: rowState.petDashboard) != nil {
                        BotPetMark(profile: profile, dashboard: rowState.petDashboard, pose: petPose, height: 24, follows: false)
                    } else {
                        ConduitOrb(state: orbState)
                    }
                    Text(phrase)
                        .scaledFont(.subheadline)
                        // The bot's own words read as words, not a step.
                        .foregroundStyle(petSaid.map { $0.tone == .error ? Color.red : $0.tone == .success ? Color.green : Color.primary } ?? Color.blue)
                        .lineLimit(petSaid == nil ? lineLimit : largeText ? nil : 2)
                        .contentTransition(.opacity)
                        .animation(ConduitMotion.settle, value: phrase)
                    // With its card up too: a folded run draws none, and a
                    // bar with no words says nothing.
                    if let shownBar {
                        ToolStepBarText(bar: shownBar).fixedSize()
                    }
                }
            }
            // Inside the room the taller face leaves under the words: a row
            // is clipped at its own edge.
            .overlay(alignment: .bottomLeading) {
                if let shownBar { ToolStepBarTrack(bar: shownBar).offset(y: 3) }
            }
        }
        .accessibilityElement(children: .ignore)
        // On the switch too, so turning pets on reads the pet and off stops.
        .task(id: petsShown ? rowState.petProfile.map { "\(rowState.petDashboard?.uuidString ?? "")\u{1F}\($0)" } : nil) {
            guard petsShown, let profile = rowState.petProfile else { return }
            await pets.follow(profile, on: rowState.petDashboard)
        }
        // What the bot says through its pet, read while it has one here, from
        // its own dashboard's plugin.
        .task(id: petsShown ? rowState.petProfile.flatMap { profile in
            pets.pet(for: profile, on: rowState.petDashboard) == nil ? nil : "\(rowState.petDashboard?.uuidString ?? "")\u{1F}\(profile)"
        } : nil) {
            guard petsShown, let profile = rowState.petProfile, pets.pet(for: profile, on: rowState.petDashboard) != nil else { return }
            await pets.followSaid(profile, on: rowState.petDashboard)
        }
        .accessibilityLabel(AppLocalization.string("\(identity.name) is working", table: .chat))
        .accessibilityValue(spokenPhrase)

        // The timer stays its own element, so VoiceOver reads it current.
        if largeText {
            // Under the words, not squeezed beside them.
            VStack(alignment: .leading, spacing: 6) {
                line
                timer
            }
        } else {
            HStack(spacing: 9) {
                line
                Spacer(minLength: 8)
                timer.fixedSize()
            }
        }
    }
}

/// The line a chat shows once its own turn has ended while delegate
/// agents it started still work (issue 2142): how many it waits for, and
/// that Hermes goes on when they finish. The turn isn't running, so the
/// agent's mark rests and nothing counts up. A tap opens the Delegate
/// agents sheet. While the chat shows it, ChatView asks Hermes now and
/// then which agents still run, so an end the chat never heard of doesn't
/// leave it waiting.
struct ChatAwaitingAgentsLine: View {
    let count: Int
    let showAgents: () -> Void
    /// Between two reads of the roster.
    static let refreshInterval: Duration = .seconds(15)
    @Environment(\.chatRowState) private var rowState
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let lineLimit = dynamicTypeSize.isAccessibilitySize ? nil : 1 as Int?
        Button {
            Haptics.selection()
            showAgents()
        } label: {
            HStack(spacing: 9) {
                ConduitAgentMark(identity: rowState.agentIdentity, glow: rowState.agentGlowTint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(AppLocalization.string("Waiting for \(count) background agents"))
                        .scaledFont(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(lineLimit)
                    Text("Will resume when that work finishes")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(lineLimit)
                }
                Spacer(minLength: 8)
                Image(systemName: "person.2")
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(Color.conduitAccent)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows the delegate agents")
    }
}

// MARK: - Runs of steps

/// One thinking or tool step of a run, as the run's card needs it, or a
/// progress note of a worked section (Fold progress notes).
struct ChatStepGroupMember: Equatable {
    enum Kind: Equatable {
        case thinking
        case tool
        case note
    }

    let kind: Kind
    let messageID: String
    /// A thought's or a note's settled words, for the section's key; empty
    /// for a tool.
    let words: String
    /// Nil for thinking and notes.
    let toolName: String?
    /// The tool call's own id, the same live and in history.
    let toolID: String?
    /// The run's card changes with it (placement equality re-renders the
    /// rows when a step settles).
    let running: Bool
    let timestamp: String
    let duration: TimeInterval?
    /// A thought's keys for the reader's picks (ChatRowDisclosure.thoughtKeys).
    let thoughtKeys: [String]

    init(_ message: ChatMessage) {
        messageID = message.id
        switch message.role {
        case .tool: kind = .tool
        case .reasoning: kind = .thinking
        default: kind = .note
        }
        words = kind == .tool ? "" : message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        thoughtKeys = kind != .thinking ? [] : ChatRowDisclosure.thoughtKeys(id: message.id, content: message.content)
        toolName = message.role == .tool ? message.tool?.name : nil
        toolID = message.role == .tool ? message.tool?.id : nil
        running = message.tool?.status == .running
        timestamp = message.timestamp
        duration = message.tool?.duration ?? message.stepDuration
    }

    var isThinking: Bool { kind == .thinking }
}

/// A turn's consecutive thinking and tool rows. Two or more that show read
/// as one card: collapsed to a line of their icons ("4 steps · 12s") once
/// the turn is done, one row per step when opened.
struct ChatStepGroup: Equatable {
    let members: [ChatStepGroupMember]
    /// Nothing loaded follows the run. Only with a running turn does that
    /// mean the turn may still add to it; a history window can end on a
    /// finished run too.
    let isTrailing: Bool
    /// The turn it is the work of, when Fold progress notes folds notes in
    /// too; nil for a plain run of steps.
    var worked: Worked? = nil
    /// Only queued prompts still waiting for a later turn follow the run
    /// (issue 3769): While running's One step at a time still treats it as
    /// the live run's tail.
    var onlyQueuedPromptsFollow = false

    /// What a worked section knows of its turn.
    struct Worked: Equatable {
        /// The message that started the turn: its words seed the section's
        /// key, the same live and in history.
        var prompt = ""
        /// Which of the turns with that same prompt it is, from 1.
        var promptOrdinal = 1
        /// Which of its turn's worked sections it is, from 0.
        var section = 0
        var startAt: String?
        var endAt: String?
        /// Hermes' own duration for the turn (`_turnDuration`).
        var duration: TimeInterval?

        init() {}

        /// The turn whose rows begin `rows`, its own message first when
        /// one started it.
        init(turn rows: ArraySlice<ChatMessage>) {
            for (offset, row) in rows.enumerated() {
                if row.startsATurn {
                    guard offset == 0 else { return }
                    prompt = Self.prompt(of: row)
                    startAt = row.timestamp
                }
                if let duration = row.turnDuration { self.duration = duration }
                if row.role == .assistant { endAt = row.timestamp }
            }
        }

        static func prompt(of message: ChatMessage) -> String {
            message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// The run's first row; it keeps the run's open or closed choice.
    var id: String { members.first?.messageID ?? "" }

    /// Where the run's summary is kept (ChatStepSummaries).
    var summaryKey: String? { ChatStepSummaries.key(toolIDs: members.map(\.toolID)) }

    /// A worked section's key when it has no call of its own to be found by:
    /// its turn's prompt, its place among the turn's sections and its first
    /// settled words, the same live and in history (a hash for this run of
    /// Conduit, as a thought's).
    var sectionKey: String? {
        guard let worked, let first = members.first(where: { !$0.words.isEmpty }) else { return nil }
        let kind = first.isThinking ? "thought" : "note"
        let words = [worked.prompt, String(worked.promptOrdinal), String(worked.section), kind, first.words]
        return String(words.joined(separator: "\u{0}").hashValue)
    }

    /// Which rows a worked section folds: steps, saved and live notes, and
    /// words stored with the tool call they led into while the turn runs or
    /// once a reply follows them in the turn. Words nothing followed are the
    /// reply itself.
    static func workFlags(_ messages: [ChatMessage], running: Bool = false) -> [Bool] {
        var flags = [Bool](repeating: false, count: messages.count)
        var answered = running
        // The turn's next call is a question or a board, past any words,
        // thinking or notices between: the words leading into it are part of
        // what it says. Read here, off the rows: a call can become a board
        // only once its result is in.
        var introduces = false
        for index in messages.indices.reversed() {
            let message = messages[index]
            if message.startsATurn {
                answered = false
                introduces = false
            }
            guard message.role == .assistant else {
                flags[index] = isStep(message)
                if message.role == .clarify {
                    introduces = true
                } else if message.role == .tool, let tool = message.tool {
                    // A show still running is about to be a board.
                    let drawing = tool.status == .running && tool.name.lowercased() == RichCard.toolName
                    introduces = !flags[index] || drawing
                }
                continue
            }
            guard !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            // Words that draw a board stay out with it (LineBoards).
            flags[index] = !introduces && (message.historyCommentary != nil || message.aside == .live
                || (message.aside == .beforeTool && answered))
                && !(message.content.contains("::conduit-board") && !LineBoards.ids(in: message.content).isEmpty)
            if !flags[index] { answered = true }
        }
        return flags
    }

    static func isStep(_ message: ChatMessage) -> Bool {
        switch message.role {
        case .reasoning:
            return !message.content.isEmpty
        case .tool:
            // A clarify reads as its own question card (#394), and cards
            // Hermes showed are part of the reply.
            guard let tool = message.tool else { return false }
            return tool.name.lowercased() != "clarify" && !RichCard.hasCards(message)
        default:
            return false
        }
    }

    /// The steps the display settings show; a note always shows.
    func visibleMembers(showReasoning: Bool, showTools: Bool) -> [ChatStepGroupMember] {
        members.filter { member in
            switch member.kind {
            case .thinking: showReasoning
            case .tool: showTools
            case .note: true
            }
        }
    }

    /// The steps a run's header counts: the ones Settings shows, thoughts
    /// shown on request aside (as a summary counts them), or the thoughts
    /// shown when Settings shows none of its steps.
    func countedMembers(showReasoning: Bool, thinkingShown: Bool, showTools: Bool) -> [ChatStepGroupMember] {
        let settingsVisible = visibleMembers(showReasoning: showReasoning, showTools: showTools)
        guard thinkingShown, settingsVisible.isEmpty else { return settingsVisible }
        return visibleMembers(showReasoning: true, showTools: showTools)
    }

    var hasThinking: Bool { members.contains(where: \.isThinking) }
}

struct ChatStepPlacement: Equatable {
    let group: ChatStepGroup
    let index: Int

    /// Whether this step's row draws anything (ChatStepRowBody): one hidden
    /// by the display settings, or inside a collapsed run (whose first row
    /// draws the run's line), draws nothing. The transcript leaves such rows
    /// out, because a LazyVStack spaces every row it is given, empty or not:
    /// a collapsed run of seven steps sat seven row spacings above the reply.
    @MainActor
    func drawsRow(
        messageID: String,
        preferences: ProfileDisplayPreferences,
        isBusy: Bool,
        disclosure: ChatRowDisclosure
    ) -> Bool {
        let showReasoning = preferences.showReasoning
            || (preferences.offersShowThinking && disclosure.showsThinking(in: group))
        let visible = group.visibleMembers(showReasoning: showReasoning, showTools: preferences.showToolProgress)
        guard let position = visible.firstIndex(where: { $0.messageID == messageID }) else { return false }
        guard visible.count >= 2 || group.worked != nil, position > 0 else { return true }
        return runIsOpen(preferences: preferences, isBusy: isBusy, disclosure: disclosure)
    }

    /// Whether this run of two or more steps is open: the reader's pick,
    /// else Settings > Chat's Open tool cards for a run live or done, or
    /// its Open thinking for a run with a thought it shows. The
    /// row body (ChatStepRowBody) and drawsRow both read it, so a run the
    /// transcript keeps rows for is the run the body opens.
    @MainActor
    func runIsOpen(preferences: ProfileDisplayPreferences, isBusy: Bool, disclosure: ChatRowDisclosure) -> Bool {
        let live = group.isTrailing && isBusy
        // Open thinking opens a run whose thoughts Settings shows, too.
        let showsThoughts = preferences.showReasoning && group.hasThinking
        return disclosure.isGroupExpanded(group, default: preferences.opensStepRun(live: live, showsThoughts: showsThoughts))
    }

    /// The step While running keeps open with One step at a time: the newest
    /// visible step of a kind set to While running, in this live run. Nil for
    /// Whole turn, or once the run is no longer live (a queued prompt still
    /// waiting for its turn does not end it).
    @MainActor
    func activeStepID(
        preferences: ProfileDisplayPreferences,
        isBusy: Bool,
        disclosure: ChatRowDisclosure,
        liveThinking: Bool = false
    ) -> String? {
        guard preferences.runningScope == .step, group.isTrailing || group.onlyQueuedPromptsFollow, isBusy else { return nil }
        let thinking = preferences.openThinking == .running
        let tools = preferences.openRunningSteps && !preferences.expandToolsByDefault
        guard thinking || tools else { return nil }
        // The live thought streaming at the end, when Thinking shows it and
        // Open thinking is While running, is the newest step: no settled card
        // stays open beside it.
        if liveThinking, preferences.showReasoning, thinking { return nil }
        let showReasoning = preferences.showReasoning
            || (preferences.offersShowThinking && disclosure.showsThinking(in: group))
        return group.visibleMembers(showReasoning: showReasoning, showTools: preferences.showToolProgress)
            .last(where: { member in
                switch member.kind {
                case .thinking: return thinking
                case .tool: return tools
                case .note: return false
                }
            })?.messageID
    }
}

extension ChatMessageScrollTarget {
    /// A system row the transcript draws as a review card (MessageBubble):
    /// rows saved before reviews were tagged are told by their text.
    static func drawsReviewCard(_ message: ChatMessage) -> Bool {
        message.role == .system
            && (message.review != nil || MessageNormalizer.reviewActivity(fromText: message.content) != nil)
    }

    /// Whether the transcript draws this row: a self-improvement review
    /// while "Self-improvement updates" is off doesn't, nor one inside a
    /// closed run of reviews (ChatReviewPlacement.drawsRow), and a step follows
    /// ChatStepPlacement.drawsRow. The transcript leaves out a row that
    /// draws nothing, or the stack would space it.
    @MainActor
    func drawsRow(preferences: ProfileDisplayPreferences, isBusy: Bool, disclosure: ChatRowDisclosure) -> Bool {
        if !preferences.showReviews, isReview { return false }
        if let reviewRun, !reviewRun.drawsRow(disclosure: disclosure) { return false }
        return step?.drawsRow(messageID: id, preferences: preferences, isBusy: isBusy, disclosure: disclosure) ?? true
    }
}

// MARK: - Runs of reviews

/// Consecutive self-improvement reviews. Two or more read as one line
/// ("5 self-improvement reviews") with the last one's time, each card when
/// opened (#1518): a run of skill updates at the end of a chat filled the
/// screen. Closed by default, so a chat opens with them folded every time.
/// Reviews only report what Hermes saved; approvals, questions and errors
/// are rows of their own and end the run, so nothing that needs the reader
/// is ever folded into it.
struct ChatReviewRun: Equatable {
    let memberIDs: [String]
    let lastTimestamp: String

    /// The run's first row; it keeps the run's open or closed choice.
    var id: String { memberIDs.first ?? "" }
    var count: Int { memberIDs.count }
}

struct ChatReviewPlacement: Equatable {
    let run: ChatReviewRun
    let index: Int

    /// The run's first row draws its line, and its own card under the line
    /// while open; the others draw only while it is open.
    @MainActor
    func drawsRow(disclosure: ChatRowDisclosure) -> Bool {
        guard run.count >= 2, index > 0 else { return true }
        return disclosure.isGroupExpanded(run.id, default: false)
    }
}

/// How long steps took. Live steps are timed by Conduit (start stamped on
/// the row, end when it settles); history steps by Hermes' own duration
/// when it sends one, else its row times.
enum ChatStepTiming {
    static func elapsed(from start: String, to end: Date) -> TimeInterval? {
        guard let startDate = MessageTimestampFormatter.date(from: start) else { return nil }
        let value = end.timeIntervalSince(startDate)
        return value >= 0 ? value : nil
    }

    static func elapsed(from start: String, to end: String) -> TimeInterval? {
        guard let endDate = MessageTimestampFormatter.date(from: end) else { return nil }
        return elapsed(from: start, to: endDate)
    }

    /// How long a worked section's turn took: Hermes' own duration, else the
    /// turn's times, else its rows'. Live, since the turn began.
    static func workedSpan(of group: ChatStepGroup, isLive: Bool, now: Date = Date()) -> TimeInterval? {
        let start = group.worked?.startAt
        if isLive {
            let from = start.flatMap(MessageTimestampFormatter.date(from:))
                ?? group.members.lazy.compactMap { MessageTimestampFormatter.date(from: $0.timestamp) }.first
            return from.map { max(0, now.timeIntervalSince($0)) }
        }
        if let duration = group.worked?.duration { return duration }
        if let start, let end = group.worked?.endAt, let value = elapsed(from: start, to: end) { return value }
        return span(of: group.members)
    }

    /// From the first step's start to the last one's end; nil when the
    /// steps carry no usable times.
    static func span(of members: [ChatStepGroupMember]) -> TimeInterval? {
        var first: Date?
        var last: Date?
        for member in members {
            guard let start = MessageTimestampFormatter.date(from: member.timestamp) else { continue }
            let end = start.addingTimeInterval(member.duration ?? 0)
            first = min(first ?? start, start)
            last = max(last ?? end, end)
        }
        guard let first, let last else { return nil }
        return last.timeIntervalSince(first)
    }

    /// "12s", "1m 5s"; nil under a second, which reads as no time at all.
    static func text(_ seconds: TimeInterval?) -> String? {
        formatted(seconds, width: .narrow)
    }

    /// The same time in words, for VoiceOver ("12 seconds").
    static func spokenText(_ seconds: TimeInterval?) -> String? {
        formatted(seconds, width: .wide)
    }

    private static func formatted(_ seconds: TimeInterval?, width: Duration.UnitsFormatStyle.UnitWidth) -> String? {
        guard let seconds, seconds.isFinite, seconds >= 1 else { return nil }
        return Duration.seconds(seconds.rounded())
            .formatted(
                .units(allowed: [.hours, .minutes, .seconds], width: width)
                    .locale(AppLocalization.formattingLocale)
            )
    }
}

/// A thinking or tool row that belongs to a run of steps. Alone it is the
/// plain step card; with others it draws its slice of the run's card, or
/// nothing while the run is collapsed (the first row shows the summary,
/// which also tops the open card).
struct ChatStepRow: View {
    let message: ChatMessage
    let placement: ChatStepPlacement
    var gatewayResolver: GatewayMediaDataURLResolver? = nil
    @Environment(\.chatRowState) private var rowState
    @Environment(\.chatRowDisclosure) private var disclosure
    @Environment(\.chatRowActions) private var actions

    var body: some View {
        let preferences = rowState.displayPreferences
        let key = placement.group.summaryKey
        if let disclosure {
            ChatStepRowBody(
                message: message,
                placement: placement,
                disclosure: disclosure,
                gatewayResolver: gatewayResolver,
                toggles: disclosure.groupToggles,
                profileShowsReasoning: preferences.showReasoning,
                offersShowThinking: preferences.offersShowThinking,
                showTools: preferences.showToolProgress,
                preferences: preferences,
                isBusy: rowState.isBusy,
                liveThinking: rowState.liveThinking,
                summary: key.flatMap { rowState.stepSummaries[$0] },
                lookingBack: key.map { rowState.stepSummariesAsked.contains($0) } ?? false,
                explain: rowState.canExplainStepRuns && key != nil ? { [actions] in
                    actions.required.explainStepRun(firstMessageID: placement.group.id)
                } : nil
            )
        } else {
            ChatStepRowBody.single(message, gatewayResolver: gatewayResolver)
        }
    }
}

/// A progress note in its turn's worked section: what Hermes said while it
/// worked, with the actions a note has outside the section (Copy, Read aloud
/// and the ⋯ with Quote).
private struct ChatProgressNoteRow: View {
    let message: ChatMessage
    var gatewayResolver: GatewayMediaDataURLResolver?
    @Environment(\.chatRowActions) private var rowActions

    var body: some View {
        HStack(alignment: .top, spacing: ChatStepStyle.iconGap) {
            ChatStepIcon(symbol: ChatStepStyle.noteSymbol, tint: .secondary, size: ChatStepStyle.iconSize)
            VStack(alignment: .leading, spacing: 0) {
                MarkdownText(
                    source: message.content,
                    gatewayMediaDataURL: gatewayResolver.map { resolver in
                        { path in await resolver.dataURL(for: path) }
                    }
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                if let rowActions {
                    HStack(spacing: 4) {
                        Spacer(minLength: 0)
                        AssistantMessageActions(message: message)
                        ReadAloudButton(message: message, controller: rowActions.appState.messageReadAloudController)
                        AssistantMessageMoreMenu(message: message)
                    }
                    .conduitFixedGlyph()
                }
            }
        }
        .padding(.horizontal, ChatStepStyle.rowHorizontalPadding)
        .padding(.vertical, ChatStepStyle.rowVerticalPadding)
    }
}

private struct ChatStepRowBody: View {
    let message: ChatMessage
    let placement: ChatStepPlacement
    let disclosure: ChatRowDisclosure
    var gatewayResolver: GatewayMediaDataURLResolver?
    @ObservedObject var toggles: ChatStepGroupToggles
    /// Settings > Chat's Thinking is Show.
    let profileShowsReasoning: Bool
    /// It is On request: a run's menu can show its thinking anyway.
    let offersShowThinking: Bool
    let showTools: Bool
    /// Settings > Chat's Open tool cards, which says whether a run opens
    /// before the reader picks (ProfileDisplayPreferences.opensStepRun,
    /// as drawsRow reads it).
    let preferences: ProfileDisplayPreferences
    let isBusy: Bool
    /// The running turn's live thinking row is drawn at the end of the
    /// transcript (ChatLiveThinkingRow).
    var liveThinking = false
    /// The run's summary, once Hermes wrote one.
    var summary: String?
    /// Hermes is writing it now.
    var lookingBack = false
    /// Asks Hermes to explain the run (its menu), when it can.
    var explain: (() -> Void)?

    @ViewBuilder
    static func single(
        _ message: ChatMessage,
        grouped: Bool = false,
        thinkingShown: Bool = false,
        live: Bool = false,
        active: Bool = false,
        opensTool: Bool? = nil,
        gatewayResolver: GatewayMediaDataURLResolver? = nil
    ) -> some View {
        if message.role == .assistant {
            ChatProgressNoteRow(message: message, gatewayResolver: gatewayResolver)
        } else if message.role == .reasoning {
            ThinkingCard(message: message, grouped: grouped, shownAnyway: thinkingShown, live: live, active: active)
        } else {
            ToolCard(message: message, grouped: grouped, opensByDefault: opensTool)
        }
    }

    /// The reader asked to see this run's thinking (its menu or its reply's).
    private var thinkingShown: Bool {
        offersShowThinking && disclosure.showsThinking(in: placement.group)
    }

    /// Show thinking or Hide thinking, while Settings > Chat's Thinking is
    /// On request and the turn is done with the run.
    private var thinkingReveal: ChatThinkingReveal? {
        let group = placement.group
        guard offersShowThinking, group.hasThinking, !(group.isTrailing && isBusy) else { return nil }
        return ChatThinkingReveal(group: group, disclosure: disclosure)
    }

    var body: some View {
        let group = placement.group
        let thinkingShown = self.thinkingShown
        let visible = group.visibleMembers(showReasoning: profileShowsReasoning || thinkingShown, showTools: showTools)
        let counted = group.countedMembers(showReasoning: profileShowsReasoning, thinkingShown: thinkingShown, showTools: showTools)
        let live = group.isTrailing && isBusy
        // While running's One step at a time opens only the step Hermes is on.
        let activeID = placement.activeStepID(preferences: preferences, isBusy: isBusy, disclosure: disclosure, liveThinking: liveThinking)
        let isActive = activeID == message.id
        let opensTool = preferences.opensToolCard(live: live, active: isActive)
        if let position = visible.firstIndex(where: { $0.messageID == message.id }) {
            if visible.count < 2, group.worked == nil {
                // Whichever step is left showing carries the run's summary
                // and menu, a thought too when Settings > Chat hides the
                // tools (a run with no tool call has no Explain).
                if summary != nil || lookingBack || explain != nil || thinkingReveal != nil {
                    singleExplained(thinkingShown: thinkingShown)
                } else {
                    Self.single(message, thinkingShown: thinkingShown, live: live, active: isActive, opensTool: opensTool)
                }
            } else {
                // Open while the turn is still adding steps, so each one shows
                // as it happens (unless Open tool cards is When I open them:
                // the count grows on one line); one line once it is done.
                // Not over a step still marked running, hidden ones included.
                let offersExplain = !live && !group.members.contains(where: \.running)
                let expanded = placement.runIsOpen(preferences: preferences, isBusy: isBusy, disclosure: disclosure)
                let isFirst = position == 0
                let isLast = position == visible.count - 1
                if expanded {
                    VStack(alignment: .leading, spacing: 0) {
                        if isFirst {
                            ChatStepGroupHeader(
                                group: group,
                                members: visible,
                                isLive: live,
                                expanded: true,
                                summary: summary,
                                lookingBack: lookingBack,
                                explain: offersExplain ? explain : nil,
                                thinking: thinkingReveal,
                                counted: counted,
                                toggle: { toggle(group, to: false) }
                            )
                        }
                        Self.single(message, grouped: true, thinkingShown: thinkingShown, live: live, active: isActive, opensTool: opensTool, gatewayResolver: gatewayResolver)
                    }
                    .background {
                        ChatStepSegmentShape(roundsTop: isFirst, roundsBottom: isLast)
                            .fill(Color.primary.opacity(0.05))
                        ChatStepSegmentBorder(roundsTop: isFirst, roundsBottom: isLast)
                            .stroke(Color.primary.opacity(0.07), lineWidth: 0.5)
                    }
                    // Close the transcript's gap to the row above: one card.
                    .padding(.top, isFirst ? 0 : -ChatStepStyle.transcriptRowSpacing)
                    // The run's open line doesn't fade over its folded one.
                    .transition(.rowFoldSwap)
                } else if isFirst {
                    ChatStepGroupHeader(
                        group: group,
                        members: visible,
                        isLive: live,
                        expanded: false,
                        summary: summary,
                        lookingBack: lookingBack,
                        explain: offersExplain ? explain : nil,
                        thinking: thinkingReveal,
                        counted: counted,
                        toggle: { toggle(group, to: true) }
                    )
                    .chatStepCard()
                    .transition(.rowFoldSwap)
                }
            }
        }
    }

    /// A lone step: its card, then what Hermes said about its run, if it
    /// was asked (its menu).
    private func singleExplained(thinkingShown: Bool) -> some View {
        let live = placement.group.isTrailing && isBusy
        let isActive = placement.activeStepID(preferences: preferences, isBusy: isBusy, disclosure: disclosure, liveThinking: liveThinking) == message.id
        return VStack(alignment: .leading, spacing: 6) {
            Self.single(
                message,
                thinkingShown: thinkingShown,
                live: live,
                active: isActive,
                opensTool: preferences.opensToolCard(live: live, active: isActive)
            )
            if let summary {
                Text(summary)
                    .scaledFont(.subheadline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, ChatStepStyle.rowHorizontalPadding)
            }
            if lookingBack {
                ChatStepLookingBack()
                    .padding(.horizontal, ChatStepStyle.rowHorizontalPadding)
            }
        }
        .chatStepMenu(
            // Like the run's line: only once the turn is done with it.
            explain: (lookingBack || placement.group.members.contains(where: \.running) || (placement.group.isTrailing && isBusy)) ? nil : explain,
            title: summary == nil ? AppLocalization.string("Explain this step", table: .chat) : AppLocalization.string("Explain again", table: .chat),
            thinking: thinkingReveal
        )
    }

    private func toggle(_ group: ChatStepGroup, to expanded: Bool) {
        withAnimation(ConduitMotion.response) {
            Haptics.light()
            disclosure.willToggleGroup(group, to: expanded)
        }
    }
}

/// The run's line: its steps' icons (collapsed), how many and how long,
/// and the chevron that opens or closes it.
private struct ChatStepGroupHeader: View {
    let group: ChatStepGroup
    let members: [ChatStepGroupMember]
    let isLive: Bool
    let expanded: Bool
    /// What the run did, a few lines: under its icons folded, under the
    /// count at the top of the card open.
    var summary: String?
    var lookingBack = false
    /// Asks Hermes for the summary, or a new one (the run's menu).
    var explain: (() -> Void)?
    /// Shows or hides the run's thinking (the run's menu).
    var thinking: ChatThinkingReveal?
    /// The steps its count and time are of: `members` but for thoughts
    /// shown on request.
    var counted: [ChatStepGroupMember]?
    let toggle: () -> Void
    @ObservedObject private var appLanguage = AppLanguageStore.shared

    private struct Look {
        let symbol: String
        let tint: Color
    }

    private static func look(_ member: ChatStepGroupMember) -> Look {
        if member.kind == .note { return Look(symbol: ChatStepStyle.noteSymbol, tint: .secondary) }
        guard let name = member.toolName else {
            return Look(symbol: ChatStepStyle.thinking.symbol, tint: ChatStepStyle.thinking.tint)
        }
        let style = ChatStepStyle(toolName: name)
        return Look(symbol: style.symbol, tint: style.tint)
    }

    /// The steps the discs draw: the ones counted, so the folded line
    /// shows the steps its count names.
    private var drawnMembers: [ChatStepGroupMember] { counted ?? members }

    /// One disc per kind of step, in order of first use.
    private var icons: [Look] {
        var seen = Set<String>()
        var result: [Look] = []
        for member in drawnMembers {
            let look = Self.look(member)
            if seen.insert(look.symbol).inserted { result.append(look) }
            if result.count == Self.maxIcons { break }
        }
        return result
    }

    private static let maxIcons = 5

    /// Over a summary: one disc per step, in order, as many as fit, then
    /// an ellipsis.
    private var stepIcons: some View {
        let members = drawnMembers
        let looks = members.prefix(Self.maxStepIcons).map(Self.look)
        // Each count tried in turn, the most first: all of them when the
        // run is short enough, else the cap with an ellipsis.
        let most = min(members.count, Self.maxStepIcons)
        let fits = Array(stride(from: most, through: 1, by: -1))
        return ViewThatFits(in: .horizontal) {
            ForEach(fits, id: \.self) { shown in
                HStack(spacing: 4) {
                    ForEach(Array(looks.prefix(shown).enumerated()), id: \.offset) { _, icon in
                        ChatStepIcon(symbol: icon.symbol, tint: icon.tint, size: 22)
                    }
                    if shown < members.count {
                        Text(verbatim: "…")
                            .scaledFont(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
    }

    private static let maxStepIcons = 16

    /// The run's count and, once it is done, its time (a running turn's
    /// time is on the working line): shown, then spoken.
    private var title: (shown: String, spoken: String) {
        let counted = self.counted ?? members
        let count = AppLocalization.string("\(counted.count) steps", table: .chat)
        let span = isLive ? nil : ChatStepTiming.span(of: counted)
        guard let time = ChatStepTiming.text(span),
              let spoken = ChatStepTiming.spokenText(span) else { return (count, count) }
        return ("\(count) · \(time)", "\(count), \(spoken)")
    }

    /// A worked section's line, "Worked for 1m 12s · 4 tools", or "Working
    /// for" while its turn runs: shown, then spoken.
    private func workedTitle(at now: Date) -> (shown: String, spoken: String) {
        let span = ChatStepTiming.workedSpan(of: group, isLive: isLive, now: now)
        var shown = isLive ? AppLocalization.string("Working…") : AppLocalization.string("Worked", table: .chat)
        var spoken = shown
        if let time = ChatStepTiming.text(span), let said = ChatStepTiming.spokenText(span) {
            shown = isLive ? AppLocalization.string("Working for \(time)", table: .chat) : AppLocalization.string("Worked for \(time)", table: .chat)
            spoken = isLive ? AppLocalization.string("Working for \(said)", table: .chat) : AppLocalization.string("Worked for \(said)", table: .chat)
        }
        let toolCount = (counted ?? members).filter { $0.kind == .tool }.count
        guard toolCount > 0 else { return (shown, spoken) }
        let count = AppLocalization.string("\(toolCount) tools")
        return ("\(shown) · \(count)", "\(spoken), \(count)")
    }

    private func label(_ title: (shown: String, spoken: String)) -> some View {
        Group {
            if let summary, expanded {
                VStack(alignment: .leading, spacing: 8) {
                    countLayout(title)
                    summaryText(summary)
                    if lookingBack { lookingBackLine }
                }
                .accessibilityElement(children: .combine)
            } else if let summary {
                summaryLayout(summary, title: title)
            } else if lookingBack {
                VStack(alignment: .leading, spacing: 8) {
                    countLayout(title)
                    lookingBackLine
                }
                .accessibilityElement(children: .combine)
            } else {
                countLayout(title)
            }
        }
        .padding(.horizontal, ChatStepStyle.rowHorizontalPadding)
        .padding(.vertical, ChatStepStyle.rowVerticalPadding)
        .contentShape(Rectangle())
    }

    var body: some View {
        Button(action: toggle) {
            if group.worked == nil {
                // Once: it parses every step's time.
                label(title)
            } else if isLive {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    label(workedTitle(at: context.date))
                }
            } else {
                label(workedTitle(at: Date()))
            }
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed"))
        .chatStepMenu(
            // The caller leaves explain out over a step still marked running,
            // hidden ones included: Hermes isn't done with them.
            explain: lookingBack ? nil : explain,
            title: summary == nil ? AppLocalization.string("Explain these steps", table: .chat) : AppLocalization.string("Explain again", table: .chat),
            thinking: thinking
        )
    }

    private var lookingBackLine: some View { ChatStepLookingBack() }

    private var chevron: some View {
        Image(systemName: "chevron.down")
            .scaledFont(.caption.weight(.semibold))
            .foregroundStyle(.conduitTertiary)
            .rotationEffect(.degrees(expanded ? 180 : 0))
            .accessibilityHidden(true)
    }

    /// Folded with a summary: every step's icon and the count on top, the
    /// summary under them at full width, never cut.
    private func summaryLayout(_ summary: String, title: (shown: String, spoken: String)) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: ChatStepStyle.iconGap) {
                stepIcons
                Text(title.shown)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
                    .layoutPriority(1)
                    .accessibilityLabel(title.spoken)
                Spacer(minLength: 8)
                chevron
            }
            summaryText(summary)
            if lookingBack { lookingBackLine }
        }
        // Read as one: the summary, then the count and time; the button's
        // own value says folded or open.
        .accessibilityElement(children: .combine)
    }

    /// The run's summary at full width, never cut: under the icons when
    /// folded, under the count at the top of the open card.
    private func summaryText(_ summary: String) -> some View {
        Text(summary)
            .scaledFont(.subheadline)
            .foregroundStyle(.primary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Folded without a summary, or open: the kinds of steps and the count.
    private func countLayout(_ title: (shown: String, spoken: String)) -> some View {
        HStack(spacing: ChatStepStyle.iconGap) {
            if !expanded {
                HStack(spacing: 4) {
                    ForEach(icons, id: \.symbol) { icon in
                        ChatStepIcon(symbol: icon.symbol, tint: icon.tint, size: 22)
                    }
                }
            }
            Text(title.shown)
                .scaledFont(expanded ? .subheadline.weight(.semibold) : .subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityLabel(title.spoken)
            Spacer(minLength: 8)
            chevron
        }
    }
}

/// While Hermes looks back on a run or step, under its count, its old
/// summary or the step's card.
struct ChatStepLookingBack: View {
    var body: some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.mini)
            Text(AppLocalization.string("Hermes is looking back…", table: .chat))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Show thinking in a run's menu and its reply's ⋯ while Settings > Chat's
/// Thinking is On request: that run's thoughts, open, kept with the
/// conversation's other picks while Conduit runs (ChatRowDisclosure), so
/// going back to the list and opening the chat again keeps them; Hide
/// thinking puts the run back as it was. Nothing is saved to disk and
/// nothing is asked of Hermes: the rows are already loaded.
struct ChatThinkingReveal {
    let shown: Bool
    let toggle: () -> Void

    @MainActor
    init(group: ChatStepGroup, disclosure: ChatRowDisclosure) {
        let shown = disclosure.showsThinking(in: group)
        self.shown = shown
        toggle = {
            withAnimation(ConduitMotion.response) {
                Haptics.light()
                disclosure.willShowThinking(in: group, !shown)
            }
        }
    }

    var title: String {
        shown ? AppLocalization.string("Hide thinking", table: .chat) : AppLocalization.string("Show thinking", table: .chat)
    }
}

extension View {
    /// A run's or a single step's menu (touch and hold), and the same
    /// actions for VoiceOver: asks Hermes to explain it, or shows its
    /// thinking.
    @ViewBuilder
    func chatStepMenu(explain: (() -> Void)?, title: String, thinking: ChatThinkingReveal? = nil) -> some View {
        if explain != nil || thinking != nil {
            contextMenu {
                if let explain {
                    Button(action: explain) {
                        Label(title, systemImage: "text.bubble")
                    }
                }
                if let thinking {
                    Button(action: thinking.toggle) {
                        Label(thinking.title, systemImage: ChatStepStyle.thinking.symbol)
                    }
                }
            }
            .accessibilityActions {
                if let explain {
                    Button(title, action: explain)
                }
                if let thinking {
                    Button(thinking.title, action: thinking.toggle)
                }
            }
        } else {
            self
        }
    }
}

/// One row's slice of a run's card: rounded only where the card begins
/// and ends.
struct ChatStepSegmentShape: Shape {
    let roundsTop: Bool
    let roundsBottom: Bool

    func path(in rect: CGRect) -> Path {
        let radius = ChatStepStyle.cardCornerRadius
        return UnevenRoundedRectangle(
            topLeadingRadius: roundsTop ? radius : 0,
            bottomLeadingRadius: roundsBottom ? radius : 0,
            bottomTrailingRadius: roundsBottom ? radius : 0,
            topTrailingRadius: roundsTop ? radius : 0,
            // Circular, to match the hairline's arcs.
            style: .circular
        )
        .path(in: rect)
    }
}

/// The slice's hairline: its sides, plus the card's top or bottom edge
/// where it has one, so no line runs between the rows of one card.
struct ChatStepSegmentBorder: Shape {
    let roundsTop: Bool
    let roundsBottom: Bool

    func path(in rect: CGRect) -> Path {
        let rect = rect.insetBy(dx: 0.25, dy: 0.25)
        guard rect.width > 0, rect.height > 0 else { return Path() }
        if roundsTop && roundsBottom {
            return ChatStepSegmentShape(roundsTop: true, roundsBottom: true).path(in: rect)
        }
        let radius = min(ChatStepStyle.cardCornerRadius, rect.height, rect.width / 2)
        let topLeft = CGPoint(x: rect.minX, y: rect.minY)
        let topRight = CGPoint(x: rect.maxX, y: rect.minY)
        let bottomLeft = CGPoint(x: rect.minX, y: rect.maxY)
        let bottomRight = CGPoint(x: rect.maxX, y: rect.maxY)
        var path = Path()
        if roundsTop {
            // Down both sides from a rounded top edge.
            path.move(to: bottomLeft)
            path.addArc(tangent1End: topLeft, tangent2End: topRight, radius: radius)
            path.addArc(tangent1End: topRight, tangent2End: bottomRight, radius: radius)
            path.addLine(to: bottomRight)
        } else if roundsBottom {
            // Down both sides into a rounded bottom edge.
            path.move(to: topLeft)
            path.addArc(tangent1End: bottomLeft, tangent2End: bottomRight, radius: radius)
            path.addArc(tangent1End: bottomRight, tangent2End: topRight, radius: radius)
            path.addLine(to: topRight)
        } else {
            path.move(to: topLeft)
            path.addLine(to: bottomLeft)
            path.move(to: topRight)
            path.addLine(to: bottomRight)
        }
        return path
    }
}
