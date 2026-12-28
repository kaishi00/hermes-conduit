//
//  CarPlayBrowseTemplates.swift
//  Conduit
//
//  The home the voice screen takes turns with: four tabs, Talk (New voice
//  chat, the chat Listen continues, and the shortcuts), Chats, Jobs and
//  Voice (the voice mode and agent picker). The two take turns as the root
//  template, so nothing goes deeper than two levels (CarPlay allows voice
//  apps three).
//  Rows carry titles, status and an icon only, never a reply: answers are
//  always spoken.
//
//  The row models are pure so what each screen lists is testable without
//  a car; the factory turns them into CarPlay templates.
//

import CarPlay
import UIKit

// MARK: - Row models

struct CarPlayChatRow: Equatable {
    let sessionID: String
    let storedSessionID: String?
    let title: String
    let detail: String
    /// The row's icon: what kind of chat it is.
    var symbol: String = CarPlayBrowse.chatSymbol

    /// Whether this row is the chat `id` names, by either of its ids.
    func matches(_ id: String?) -> Bool {
        guard let id else { return false }
        return id == sessionID || id == storedSessionID
    }

    var thread: VoiceThreadTarget {
        VoiceThreadTarget(runtimeSessionID: sessionID, storedSessionID: storedSessionID, title: title)
    }
}

struct CarPlayJobRow: Equatable {
    let id: UUID
    let title: String
    let status: String
    var symbol: String = "hourglass"
    /// A settled job can be heard again; a running one has nothing to say yet.
    let canReplay: Bool
}

struct CarPlayOptionRow: Equatable {
    let title: String
    let isSelected: Bool
    /// An agent's picture, drawn in its row instead of the person symbol.
    var picture: CarPlayVoicePicture? = nil
}

/// An agent the Voice list offers: a profile of the dashboard on screen
/// (`dashboardID` nil) or of another combined dashboard.
struct CarPlayAgent: Equatable {
    let dashboardID: UUID?
    let profile: String
}

struct CarPlayModeRow: Equatable {
    let mode: CarPlayVoiceMode
    let title: String
    let isSelected: Bool
    var symbol: String { mode.symbol }
}

/// The chats the car's chat list offers: pinned ones first, then recent.
struct CarPlayChatList: Equatable {
    var pinned: [CarPlayChatRow]
    var recent: [CarPlayChatRow]
}

enum CarPlayBrowse {
    /// CarPlay's driving list limit: at most 12 rows per list template.
    static let maximumListItems = 12

    /// Effective driving list cap, honoring CarPlay's system limit when tighter.
    @MainActor
    static var drivingItemCap: Int {
        let systemLimit = CPListTemplate.maximumItemCount
        return systemLimit > 0 ? min(systemLimit, maximumListItems) : maximumListItems
    }

    /// Chats in the list; with the New voice chat row the list holds twelve,
    /// what CarPlay shows of a list while driving.
    static let maximumChats = 11

    /// Pinned chats first, then the most recent others, together at most
    /// `maximumChats`. Pinned chats are newest first too, until
    /// `arrangePinned` puts them in the order set on the phone (issue 1354).
    static func chatList(
        from sessions: [SessionSummary],
        isPinned: (SessionSummary) -> Bool,
        arrangePinned: ([SessionSummary]) -> [SessionSummary] = { $0 }
    ) -> CarPlayChatList {
        let pinned = Array(arrangePinned(newestFirst(sessions.filter(isPinned))).prefix(maximumChats)).map { session in
            var pinnedRow = row(for: session)
            pinnedRow.symbol = pinSymbol
            return pinnedRow
        }
        let others = sessions.filter { !isPinned($0) }
        let recent = Array(recentChats(from: others).prefix(maximumChats - pinned.count))
        return CarPlayChatList(pinned: pinned, recent: recent)
    }

    /// The most recent unarchived chats, newest first. Rows without an
    /// activity time keep their listed order after the dated ones.
    static func recentChats(from sessions: [SessionSummary]) -> [CarPlayChatRow] {
        newestFirst(sessions).prefix(maximumChats).map(row(for:))
    }

    private static func newestFirst(_ sessions: [SessionSummary]) -> [SessionSummary] {
        sessions.enumerated()
            .filter { !$0.element.isArchived }
            .sorted { lhs, rhs in
                switch (lhs.element.lastActivityAt, rhs.element.lastActivityAt) {
                case let (left?, right?) where left != right: return left > right
                case (.some, nil): return true
                case (nil, .some): return false
                default: return lhs.offset < rhs.offset
                }
            }
            .map(\.element)
    }

    private static func row(for session: SessionSummary) -> CarPlayChatRow {
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return CarPlayChatRow(
            sessionID: session.id,
            storedSessionID: session.storedSessionId,
            title: title.isEmpty ? AppLocalization.string("New Chat") : title,
            detail: session.updatedLabel,
            symbol: chatSymbol(for: session.source)
        )
    }

    static let chatSymbol = "bubble.left.fill"
    static let pinSymbol = "pin.fill"

    /// Saved calls and voice jobs look like what they are; every other
    /// chat is a speech bubble.
    static func chatSymbol(for source: SessionSource) -> String {
        switch source {
        case .voice: return "waveform"
        case .voiceJob: return "checklist"
        case .cron: return "clock.fill"
        default: return chatSymbol
        }
    }

    /// Background Voice Jobs, newest first, capped to CarPlay's driving item
    /// limit. When over the cap, jobs waiting for input and active jobs are
    /// kept ahead of older settled jobs.
    @MainActor
    static func jobRows(from jobs: [VoiceBackgroundJob], limit: Int? = nil) -> [CarPlayJobRow] {
        let cap = max(0, limit ?? drivingItemCap)
        let nonThread = jobs.filter { !$0.isThreadTurn }
        let kept: [VoiceBackgroundJob]
        if nonThread.count > cap {
            let prioritized = nonThread.sorted { lhs, rhs in
                let leftRank = jobPriorityRank(lhs.status)
                let rightRank = jobPriorityRank(rhs.status)
                if leftRank != rightRank { return leftRank < rightRank }
                return lhs.startedAt > rhs.startedAt
            }
            kept = Array(prioritized.prefix(cap)).sorted { $0.startedAt > $1.startedAt }
        } else {
            kept = nonThread.sorted { $0.startedAt > $1.startedAt }
        }
        return kept.map { job in
            CarPlayJobRow(
                id: job.id,
                title: job.title,
                status: statusText(job.status),
                symbol: statusSymbol(job.status),
                canReplay: !job.status.isActive
            )
        }
    }

    private static func jobPriorityRank(_ status: VoiceBackgroundJob.Status) -> Int {
        switch status {
        case .needsInput: return 0
        case .starting, .running: return 1
        case .finished, .failed, .cancelled: return 2
        }
    }

    static func statusText(_ status: VoiceBackgroundJob.Status) -> String {
        switch status {
        case .starting, .running: return AppLocalization.string("Running")
        case .needsInput: return AppLocalization.string("Waiting for you")
        case .finished: return AppLocalization.string("Done")
        case .failed: return AppLocalization.string("Failed")
        case .cancelled: return AppLocalization.string("Cancelled")
        }
    }

    static func statusSymbol(_ status: VoiceBackgroundJob.Status) -> String {
        switch status {
        case .starting, .running: return "hourglass"
        case .needsInput: return "questionmark.bubble.fill"
        case .finished: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle.fill"
        }
    }

    static func modeRows(current: CarPlayVoiceMode) -> [CarPlayModeRow] {
        CarPlayVoiceMode.all.map { CarPlayModeRow(mode: $0, title: $0.title, isSelected: $0 == current) }
    }

    /// Agents (Hermes profiles) to switch between, across a combined group
    /// (no-switch stage 2): the dashboard on screen's profiles and every
    /// other combined dashboard's, in the group's one order. Only one of the
    /// dashboard on screen is selected, or `picked`, another dashboard's the
    /// car calls with no switch; empty when there is only one, so the
    /// picker shows no choice that does nothing.
    static func agentRows(
        agents: [CarPlayAgent],
        active: String,
        picked: CarPlayAgent? = nil,
        displayName: (CarPlayAgent) -> String,
        picture: (CarPlayAgent) -> CarPlayVoicePicture? = { _ in nil }
    ) -> [CarPlayOptionRow] {
        guard agents.count > 1 else { return [] }
        return agents.map { agent in
            let selected = picked.map { $0 == agent } ?? (agent.dashboardID == nil && agent.profile == active)
            return CarPlayOptionRow(title: displayName(agent), isSelected: selected, picture: picture(agent))
        }
    }

    /// Shortcut icons, given out in order so shortcuts are told apart at a glance.
    static let shortcutSymbols = [
        "sparkles", "sun.max.fill", "calendar", "envelope.fill",
        "checklist", "newspaper.fill", "house.fill", "bolt.fill",
    ]

    static func shortcutSymbol(at index: Int) -> String {
        shortcutSymbols[index % shortcutSymbols.count]
    }
}

extension CarPlayVoiceMode {
    static let all: [CarPlayVoiceMode] = [.classic, .geminiLive, .qwenLive, .gptLive, .grokLive, .localLive]

    var symbol: String {
        switch self {
        case .classic: return "mic.fill"
        case .geminiLive: return "sparkles"
        case .qwenLive: return "waveform.circle.fill"
        case .gptLive: return "waveform"
        case .grokLive: return "bolt.fill"
        case .localLive: return "server.rack"
        }
    }

    var title: String {
        switch self {
        case .classic: return AppLocalization.string("Classic voice")
        case .geminiLive: return AppLocalization.string("Gemini Live")
        case .qwenLive: return AppLocalization.string("Qwen Live")
        case .gptLive: return AppLocalization.string("GPT-Live")
        case .grokLive: return AppLocalization.string("Grok Live")
        case .localLive: return AppLocalization.string("Local Live")
        }
    }

    /// The same mode as Settings > Voice > Voice mode names it.
    var choice: VoiceModeChoice {
        switch self {
        case .classic: return .classic
        case .geminiLive: return .gemini
        case .qwenLive: return .qwen
        case .gptLive: return .gpt
        case .grokLive: return .grok
        case .localLive: return .local
        }
    }
}

// MARK: - Templates

/// What the browse screens' rows do when tapped. MainActor-facing; the
/// coordinator bridges them into AppState.
@MainActor
struct CarPlayBrowseHandlers {
    var openChat: (CarPlayChatRow) -> Void = { _ in }
    var newVoiceChat: () -> Void = {}
    var replayJob: (UUID) -> Void = { _ in }
    var runShortcut: (CarPlayShortcut) -> Void = { _ in }
    var selectMode: (CarPlayVoiceMode) -> Void = { _ in }
    var selectAgent: (Int) -> Void = { _ in }
    var openSharedBots: () -> Void = {}
}

/// The home's tabs, in the order the car shows them.
enum CarPlayHomeTab: Int, CaseIterable, Equatable {
    case talk
    case chats
    case jobs
    case voice

    var title: String {
        switch self {
        case .talk: return AppLocalization.string("Talk")
        case .chats: return AppLocalization.string("Chats")
        case .jobs: return AppLocalization.string("Jobs")
        case .voice: return AppLocalization.string("Voice")
        }
    }

    var symbol: String {
        switch self {
        case .talk: return "mic.fill"
        case .chats: return "bubble.left.and.bubble.right.fill"
        case .jobs: return "checklist"
        case .voice: return "waveform.circle.fill"
        }
    }
}

/// Tells the coordinator which tab the car shows, so a tab the driver
/// picks is never overridden by one Conduit was about to select.
final class CarPlayTabBarObserver: NSObject, CPTabBarTemplateDelegate {
    private let onSelect: @MainActor (CPTemplate) -> Void

    init(onSelect: @escaping @MainActor (CPTemplate) -> Void) {
        self.onSelect = onSelect
    }

    func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
        let onSelect = onSelect
        CarPlayMainThread.run { onSelect(selectedTemplate) }
    }
}

/// The home's tab bar and the list on each tab, which the coordinator
/// keeps current while the car is connected.
@MainActor
struct CarPlayHome {
    let tabBar: CPTabBarTemplate
    let talk: CPListTemplate
    let chats: CPListTemplate
    let jobs: CPListTemplate
    let voice: CPListTemplate

    /// The tabs in their order on the car. CarPlay opens a tab bar made
    /// root on its first tab, so with Choose a chat first on, Chats leads
    /// and End lands on it without showing Talk first.
    static func order(chatsFirst: Bool) -> [CarPlayHomeTab] {
        chatsFirst ? [.chats, .talk, .jobs, .voice] : CarPlayHomeTab.allCases
    }

    /// The lists in `order(chatsFirst:)`, for the tab bar.
    func templates(chatsFirst: Bool) -> [CPTemplate] {
        Self.order(chatsFirst: chatsFirst).map { list(for: $0) }
    }

    func list(for tab: CarPlayHomeTab) -> CPListTemplate {
        switch tab {
        case .talk: return talk
        case .chats: return chats
        case .jobs: return jobs
        case .voice: return voice
        }
    }
}

@MainActor
enum CarPlayBrowseTemplateFactory {
    /// The home with each tab's list empty: the lists fill once the app's
    /// state is bound, which the car's connect doesn't wait for.
    static func homeTemplate(chatsFirst: Bool = false) -> CarPlayHome {
        func tab(_ tab: CarPlayHomeTab) -> CPListTemplate {
            let list = CPListTemplate(title: tab.title, sections: [])
            list.tabTitle = tab.title
            list.tabImage = UIImage(systemName: tab.symbol)
            return list
        }
        let talk = tab(.talk)
        let chats = tab(.chats)
        let jobs = jobsTemplate(rows: [], handlers: CarPlayBrowseHandlers())
        jobs.tabTitle = CarPlayHomeTab.jobs.title
        jobs.tabImage = UIImage(systemName: CarPlayHomeTab.jobs.symbol)
        let voice = tab(.voice)
        let tabs = CarPlayHome.order(chatsFirst: chatsFirst).map { tab -> CPTemplate in
            switch tab {
            case .talk: return talk
            case .chats: return chats
            case .jobs: return jobs
            case .voice: return voice
            }
        }
        let tabBar = CPTabBarTemplate(templates: tabs)
        return CarPlayHome(tabBar: tabBar, talk: talk, chats: chats, jobs: jobs, voice: voice)
    }

    /// The Talk tab: New voice chat, the chat Listen continues and the
    /// bots others share (Guest access), then the shortcuts (or where to
    /// add them).
    static func talkSections(
        continuing chat: CarPlayChatRow?,
        shortcuts: [CarPlayShortcut],
        sharesBots: Bool = false,
        handlers: CarPlayBrowseHandlers
    ) -> [CPListSection] {
        var items = [newVoiceChatItem(handlers: handlers)]
        if let chat {
            let item = CPListItem(
                text: chat.title,
                detailText: AppLocalization.string("Continue"),
                image: symbolImage(chat.symbol)
            )
            item.handler = { _, completion in
                CarPlayMainThread.run {
                    handlers.openChat(chat)
                    completion()
                }
            }
            items.append(item)
        }
        if sharesBots {
            items.append(row(GuestCarPlayWords.sharedWithYou, symbol: "person.2.fill") { handlers.openSharedBots() })
        }
        var sections = [CPListSection(items: items)]
        let shown = Array(shortcuts.prefix(CarPlayPreferences.maximumShortcuts))
        if shown.isEmpty {
            let hint = CPListItem(
                text: AppLocalization.string("No shortcuts yet", table: .watchCarPlay),
                detailText: AppLocalization.string("Add them on your iPhone in Settings, Voice.", table: .watchCarPlay),
                image: symbolImage("bolt.fill")
            )
            hint.isEnabled = false
            sections.append(CPListSection(items: [hint], header: AppLocalization.string("Shortcuts"), sectionIndexTitle: nil))
        } else {
            sections.append(CPListSection(
                items: shown.enumerated().map { index, shortcut in
                    let item = CPListItem(
                        text: shortcut.title,
                        detailText: nil,
                        image: symbolImage(CarPlayBrowse.shortcutSymbol(at: index))
                    )
                    item.handler = { _, completion in
                        CarPlayMainThread.run {
                            handlers.runShortcut(shortcut)
                            completion()
                        }
                    }
                    return item
                },
                header: AppLocalization.string("Shortcuts"),
                sectionIndexTitle: nil
            ))
        }
        return sections
    }

    /// A guest's list: the shared bots, each with whose it is, since two
    /// owners can share bots of one name.
    static func guestSections(rows: [CarPlayGuestRow], tapped: @escaping @MainActor (CarPlayGuestRow) -> Void) -> [CPListSection] {
        [CPListSection(items: rows.map { value in
            switch value {
            case .goOn(let bot):
                return row(bot.botName, detail: AppLocalization.string("Continue") + " · " + bot.ownerName, symbol: "bubble.left.fill") { tapped(value) }
            case .bot(let bot):
                return row(bot.botName, detail: bot.ownerName, symbol: "person.crop.circle.fill") { tapped(value) }
            case .ownHome:
                return row(AppLocalization.string("Your own Hermes", table: .watchCarPlay), symbol: "house.fill") { tapped(value) }
            case .nothing:
                let item = row(AppLocalization.string("Nothing is shared with you now", table: .watchCarPlay), symbol: "person.2.fill") {}
                item.isEnabled = false
                return item
            }
        })]
    }

    private static func row(_ text: String, detail: String? = nil, symbol: String, action: @escaping @MainActor () -> Void) -> CPListItem {
        let item = CPListItem(text: text, detailText: detail, image: symbolImage(symbol))
        item.handler = { _, completion in
            CarPlayMainThread.run {
                action()
                completion()
            }
        }
        return item
    }

    private static func newVoiceChatItem(handlers: CarPlayBrowseHandlers) -> CPListItem {
        let newChat = CPListItem(
            text: AppLocalization.string("New voice chat", table: .watchCarPlay),
            detailText: nil,
            image: symbolImage("plus.bubble.fill")
        )
        newChat.handler = { _, completion in
            CarPlayMainThread.run {
                handlers.newVoiceChat()
                completion()
            }
        }
        return newChat
    }

    /// The car screen's appearance at connect. Icons start in its colours.
    static var carStyle: UIUserInterfaceStyle = .unspecified

    /// A list or grid icon that reads on the car's light and dark screens.
    /// CarPlay draws a plain SF Symbol black whatever its appearance, so the
    /// symbol is drawn black and white as bitmaps and both go in one image
    /// asset, which lets the car swap them when its appearance changes
    /// (CarPlay Developer Guide, "Images"). Dark is the fallback: CarPlay
    /// screens are dark nearly always. Assets are kept per symbol, since an
    /// image only weakly holds the asset it came from.
    static func symbolImage(_ name: String) -> UIImage {
        let light = UITraitCollection(userInterfaceStyle: .light)
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        let asset = symbolAssets[name] ?? {
            // Large enough for the biggest slot (grid buttons), so the car
            // only ever scales it down.
            let configuration = UIImage.SymbolConfiguration(pointSize: 44)
            let symbol = UIImage(systemName: name, withConfiguration: configuration)
                ?? UIImage(systemName: "circle.fill", withConfiguration: configuration) ?? UIImage()
            let asset = UIImageAsset()
            asset.register(drawn(symbol, color: .black), with: light)
            asset.register(drawn(symbol, color: .white), with: dark)
            symbolAssets[name] = asset
            return asset
        }()
        return asset.image(with: carStyle == .light ? light : dark)
    }

    private static var symbolAssets: [String: UIImageAsset] = [:]

    private static func drawn(_ symbol: UIImage, color: UIColor) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        // 3x, the sharpest car screen.
        format.scale = 3
        let tinted = symbol.withTintColor(color, renderingMode: .alwaysOriginal)
        return UIGraphicsImageRenderer(size: symbol.size, format: format)
            .image { _ in tinted.draw(in: CGRect(origin: .zero, size: symbol.size)) }
            .withRenderingMode(.alwaysOriginal)
    }


    /// New voice chat, then the pinned and recent chats. `placeholder`
    /// stands in for the chats while there are none yet because the list
    /// is still on its way (#514).
    /// `attachedChatID` is the chat Listen talks in, which the list marks
    /// the way music apps mark what is playing.
    static func chatSections(
        chats: CarPlayChatList,
        placeholder: String? = nil,
        attachedChatID: String? = nil,
        handlers: CarPlayBrowseHandlers
    ) -> [CPListSection] {
        var sections = [CPListSection(items: [newVoiceChatItem(handlers: handlers)])]
        if !chats.pinned.isEmpty {
            sections.append(CPListSection(
                items: chatItems(chats.pinned, attachedChatID: attachedChatID, handlers: handlers),
                header: AppLocalization.string("Pinned"),
                sectionIndexTitle: nil
            ))
        }
        if !chats.recent.isEmpty {
            sections.append(CPListSection(
                items: chatItems(chats.recent, attachedChatID: attachedChatID, handlers: handlers),
                header: AppLocalization.string("Recent"),
                sectionIndexTitle: nil
            ))
        }
        if let placeholder, chats.pinned.isEmpty, chats.recent.isEmpty {
            let waiting = CPListItem(text: placeholder, detailText: nil)
            waiting.isEnabled = false
            sections.append(CPListSection(items: [waiting]))
        }
        return sections
    }

    private static func chatItems(
        _ rows: [CarPlayChatRow],
        attachedChatID: String?,
        handlers: CarPlayBrowseHandlers
    ) -> [CPListItem] {
        rows.map { row in
            let item = CPListItem(
                text: row.title,
                detailText: row.detail.isEmpty ? nil : row.detail,
                image: symbolImage(row.symbol)
            )
            if row.matches(attachedChatID) {
                item.isPlaying = true
                item.playingIndicatorLocation = .trailing
            }
            item.handler = { _, completion in
                CarPlayMainThread.run {
                    handlers.openChat(row)
                    completion()
                }
            }
            return item
        }
    }

    static func jobsTemplate(rows: [CarPlayJobRow], handlers: CarPlayBrowseHandlers) -> CPListTemplate {
        let template = CPListTemplate(title: AppLocalization.string("Voice Jobs"), sections: jobSections(rows: rows, handlers: handlers))
        template.emptyViewTitleVariants = [AppLocalization.string("No Voice Jobs", table: .watchCarPlay)]
        template.emptyViewSubtitleVariants = [AppLocalization.string("Start one from a shortcut or by asking during a call.", table: .watchCarPlay)]
        return template
    }

    static func jobSections(rows: [CarPlayJobRow], handlers: CarPlayBrowseHandlers) -> [CPListSection] {
        let items = rows.map { row in
            let item = CPListItem(text: row.title, detailText: row.status, image: symbolImage(row.symbol))
            item.handler = { _, completion in
                CarPlayMainThread.run {
                    if row.canReplay { handlers.replayJob(row.id) }
                    completion()
                }
            }
            return item
        }
        return [CPListSection(items: items)]
    }

    /// The Voice tab: the voice modes, then the agents when there is more
    /// than one, capped so total items stay within CarPlay's driving limit
    /// while keeping the currently selected agent visible.
    static func voiceSections(
        modes: [CarPlayModeRow],
        agents: [CarPlayOptionRow],
        handlers: CarPlayBrowseHandlers,
        limit: Int? = nil
    ) -> [CPListSection] {
        let cap = max(0, limit ?? CarPlayBrowse.drivingItemCap)
        let visibleModes = Array(modes.prefix(cap))
        var sections = [CPListSection(
            items: visibleModes.map { row in
                optionItem(title: row.title, symbol: row.symbol, isSelected: row.isSelected) { handlers.selectMode(row.mode) }
            },
            header: AppLocalization.string("Voice mode"),
            sectionIndexTitle: nil
        )]
        let agentBudget = max(0, cap - visibleModes.count)
        if !agents.isEmpty, agentBudget > 0 {
            let indexedAgents = Array(agents.enumerated())
            let visibleAgents: [(offset: Int, element: CarPlayOptionRow)]
            if indexedAgents.count <= agentBudget {
                visibleAgents = indexedAgents
            } else if let selectedOffset = indexedAgents.firstIndex(where: { $0.element.isSelected }),
                      selectedOffset >= agentBudget {
                visibleAgents = Array(indexedAgents.prefix(agentBudget - 1)) + [indexedAgents[selectedOffset]]
            } else {
                visibleAgents = Array(indexedAgents.prefix(agentBudget))
            }
            sections.append(CPListSection(
                items: visibleAgents.map { index, row in
                    optionItem(
                        title: row.title,
                        symbol: "person.crop.circle.fill",
                        picture: row.picture.flatMap(CarPlayVoiceArtwork.listPicture),
                        isSelected: row.isSelected
                    ) { handlers.selectAgent(index) }
                },
                header: AppLocalization.string("Agent", table: .watchCarPlay),
                sectionIndexTitle: nil
            ))
        }
        return sections
    }

    private static func optionItem(
        title: String,
        symbol: String,
        picture: UIImage? = nil,
        isSelected: Bool,
        select: @escaping () -> Void
    ) -> CPListItem {
        let item = CPListItem(
            text: title,
            detailText: nil,
            image: picture ?? symbolImage(symbol),
            accessoryImage: isSelected ? symbolImage("checkmark") : nil,
            accessoryType: .none
        )
        item.handler = { _, completion in
            CarPlayMainThread.run {
                select()
                completion()
            }
        }
        return item
    }
}
