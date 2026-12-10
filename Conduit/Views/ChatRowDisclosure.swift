import SwiftUI

/// What a transcript row uses when the reader opens or closes it (Thinking,
/// a tool card, "Show all").
///
/// It remembers each row's choice by message id. A row's own @State does not
/// survive the row being rebuilt: the live Thinking card becomes a settled
/// row with the same id when the next tool call or the reply arrives, and a
/// lazily laid out row can be rebuilt after scrolling away. Either one used
/// to fold an open card shut under the reader, which moved everything below
/// it.
///
/// And it tells the scroller first, so the row the reader tapped stays
/// where it is (TranscriptScroller.userWillToggleRow).
///
/// Not observable: a row reads it when it is built and writes it when
/// tapped, so a toggle re-renders only that row. One instance per chat view,
/// so the environment value never changes identity. Choices are kept per
/// conversation: message ids are not unique across them (rows resumed
/// without an id are numbered from 0, "0-reasoning" and so on), so another
/// conversation starts from its own choices or the defaults. Another
/// spelling of the same conversation (a new chat getting its id) keeps
/// them. A chat's choices outlast its view (ChatRowDisclosureMemory): a
/// running run the reader folded stays folded when they go back to the
/// list and open the chat again, as Open tool cards' ruling says a run the
/// reader opened or closed keeps that choice. Rows without a
/// message id ("Show all" in a long reply, the review summary) only tell
/// the scroller and keep their own state as before.
@MainActor
final class ChatRowDisclosure {
    weak var scroller: TranscriptScroller?
    /// The conversation on screen; ChatView reads it from AppState.
    var currentConversation: @MainActor () -> ChatScrollSessionIdentity = { .none }
    private var conversation = ChatScrollSessionIdentity.none
    private var states: [String: Bool] = [:]
    /// What Show thinking changed, per run, so Hide thinking puts it back.
    private var beforeThinking: [String: [String: Bool?]] = [:]
    /// Where each conversation's choices outlast this view; nil keeps them
    /// for this instance only.
    private let memory: ChatRowDisclosureMemory?

    init(memory: ChatRowDisclosureMemory? = nil) {
        self.memory = memory
    }

    func isExpanded(_ id: String, default defaultValue: Bool) -> Bool {
        followConversation()
        return states[id] ?? defaultValue
    }

    /// A tool card: kept under its call's id too, where that id is one of
    /// a kind, as a run is (isGroupExpanded).
    func isExpanded(toolCard message: ChatMessage, default defaultValue: Bool) -> Bool {
        followConversation()
        let keys = Self.toolCardKeys(message)
        guard let picked = keys.lazy.compactMap({ self.states[$0] }).first else { return defaultValue }
        if keys.contains(where: { states[$0] == nil }) {
            for key in keys { states[key] = picked }
            remember()
        }
        return picked
    }

    func willToggle(toolCard message: ChatMessage, to expanded: Bool) {
        scroller?.userWillToggleRow(message.id)
        followConversation()
        for key in Self.toolCardKeys(message) { states[key] = expanded }
        remember()
    }

    /// Call before changing the row's height, inside the same tap.
    func willToggle(_ id: String?, to expanded: Bool) {
        scroller?.userWillToggleRow(id)
        guard let id else { return }
        followConversation()
        states[id] = expanded
        remember()
    }

    /// A turn's run of steps, or a run of reviews, opens and closes as one
    /// card, drawn by all of its rows, so this one tells them:
    /// `groupToggles` publishes. Keyed by the run's first row.
    let groupToggles = ChatStepGroupToggles()

    func isGroupExpanded(_ id: String, default defaultValue: Bool) -> Bool {
        followConversation()
        return states[Self.groupKey(id)] ?? defaultValue
    }

    /// A turn's run of steps: kept under its first tool call's id too
    /// (ChatStepGroup.summaryKey), the same live and in history, since a
    /// live row's id (`tool-start-…`) isn't the one history draws it under
    /// when the chat opens again. A pick made before a call joined the run
    /// moves to that key as it is read.
    func isGroupExpanded(_ group: ChatStepGroup, default defaultValue: Bool) -> Bool {
        followConversation()
        let keys = Self.groupKeys(group)
        guard let picked = keys.lazy.compactMap({ self.states[$0] }).first else { return defaultValue }
        if keys.contains(where: { states[$0] == nil }) {
            for key in keys { states[key] = picked }
            remember()
        }
        return picked
    }

    func willToggleGroup(_ group: ChatStepGroup, to expanded: Bool) {
        scroller?.userWillToggleRow(group.id)
        followConversation()
        for key in Self.groupKeys(group) { states[key] = expanded }
        remember()
        groupToggles.revision &+= 1
    }

    func willToggleGroup(_ id: String, to expanded: Bool) {
        scroller?.userWillToggleRow(id)
        followConversation()
        states[Self.groupKey(id)] = expanded
        remember()
        groupToggles.revision &+= 1
    }

    /// Thinking the reader asked to see in one run while Settings > Chat's
    /// Thinking is On request (ChatThinkingReveal).
    func showsThinking(in groupID: String) -> Bool {
        followConversation()
        return states[Self.thinkingKey(groupID)] ?? false
    }

    /// Showing it opens the run and its thoughts too, so what appears is
    /// the thinking itself, not one more folded line; hiding it puts them
    /// back as they were.
    func willShowThinking(in group: ChatStepGroup, _ shown: Bool) {
        scroller?.userWillToggleRow(group.id)
        followConversation()
        let flag = Self.thinkingKey(group.id)
        if shown {
            if states[flag] != true {
                let opened = Self.groupKeys(group) + group.members.filter(\.isThinking).map(\.messageID)
                beforeThinking[group.id] = Dictionary(opened.map { ($0, states[$0]) }, uniquingKeysWith: { first, _ in first })
                for key in opened { states[key] = true }
            }
            states[flag] = true
        } else {
            for (key, value) in beforeThinking.removeValue(forKey: group.id) ?? [:] {
                states[key] = value
            }
            states[flag] = false
        }
        remember()
        groupToggles.revision &+= 1
    }

    private static func toolCardKeys(_ message: ChatMessage) -> [String] {
        let callKey = ChatStepSummaries.key(toolIDs: [message.tool?.id]).map { "call:" + $0 }
        return [callKey, message.id].compactMap { $0 }
    }
    private static func groupKey(_ id: String) -> String { "steps:" + id }
    private static func groupKeys(_ group: ChatStepGroup) -> [String] {
        [group.summaryKey.map { "steps:call:" + $0 }, groupKey(group.id)].compactMap { $0 }
    }
    private static func thinkingKey(_ id: String) -> String { "thinking:" + id }

    private func followConversation() {
        let current = currentConversation()
        let switched = current.profile != conversation.profile
            || (!conversation.equivalentSessionIDs.isEmpty
                && conversation.equivalentSessionIDs.isDisjoint(with: current.equivalentSessionIDs))
        let named = current.equivalentSessionIDs != conversation.equivalentSessionIDs
        conversation = current
        if switched {
            let kept = memory?.recall(current)
            states = kept?.states ?? [:]
            beforeThinking = kept?.beforeThinking ?? [:]
        } else if named, !states.isEmpty || !beforeThinking.isEmpty {
            // A new chat got its id: what was chosen before it is kept too.
            remember()
        }
    }

    private func remember() {
        memory?.keep(states: states, beforeThinking: beforeThinking, for: conversation)
    }
}

/// The rows each conversation's reader opened and closed, kept while
/// Conduit runs, so leaving a chat and coming back finds them as they were
/// (ChatRowDisclosure). Keyed by profile and the conversation's session
/// ids, any spelling of them; the most recent conversations only.
@MainActor
final class ChatRowDisclosureMemory {
    static let shared = ChatRowDisclosureMemory()
    static let conversationLimit = 50

    struct Kept {
        var profile: String?
        var sessionIDs: Set<String>
        var states: [String: Bool]
        var beforeThinking: [String: [String: Bool?]]

        func matches(_ conversation: ChatScrollSessionIdentity) -> Bool {
            profile == conversation.profile && !sessionIDs.isDisjoint(with: conversation.equivalentSessionIDs)
        }
    }

    /// Oldest first.
    private(set) var kept: [Kept] = []

    /// A conversation recalled is recent again, so one opened often stays
    /// among those kept.
    func recall(_ conversation: ChatScrollSessionIdentity) -> Kept? {
        guard !conversation.equivalentSessionIDs.isEmpty,
              let index = kept.lastIndex(where: { $0.matches(conversation) }) else { return nil }
        let entry = kept.remove(at: index)
        kept.append(entry)
        return entry
    }

    func keep(states: [String: Bool], beforeThinking: [String: [String: Bool?]], for conversation: ChatScrollSessionIdentity) {
        guard !conversation.equivalentSessionIDs.isEmpty else { return }
        var sessionIDs = conversation.equivalentSessionIDs
        kept.removeAll { entry in
            guard entry.matches(conversation) else { return false }
            sessionIDs.formUnion(entry.sessionIDs)
            return true
        }
        kept.append(Kept(profile: conversation.profile, sessionIDs: sessionIDs, states: states, beforeThinking: beforeThinking))
        if kept.count > Self.conversationLimit {
            kept.removeFirst(kept.count - Self.conversationLimit)
        }
    }
}

extension AnyTransition {
    /// What a transcript row shows only while it's open (Thinking's text, a
    /// tool card's input and output, a report's whole text), or only while
    /// it's folded (a tool card's subject line, a report's preview): it
    /// fades in where it lands, and goes at once, so the folded and opened
    /// parts never draw over each other or slide through the row. The
    /// row's cell takes its new height at once and clips the row
    /// (TranscriptCell), so a part fading or sliding out drew over the rows
    /// that had moved up under it, and a folded preview fading out under
    /// the opened text drew the two over each other (an App Store review of
    /// build 259, 2026-11-13).
    static let rowFoldSwap = AnyTransition.asymmetric(insertion: .opacity, removal: .identity)
}

/// By identity, so ChatView handing down the same instance on every body
/// evaluation never invalidates the rows that read it.
extension ChatRowDisclosure: Equatable {
    nonisolated static func == (lhs: ChatRowDisclosure, rhs: ChatRowDisclosure) -> Bool {
        lhs === rhs
    }
}

/// Observed by the step rows only, so opening or closing a run re-renders
/// them and nothing else in the transcript.
@MainActor
final class ChatStepGroupToggles: ObservableObject {
    @Published var revision: UInt64 = 0
}

private struct ChatRowDisclosureKey: EnvironmentKey {
    static let defaultValue: ChatRowDisclosure? = nil
}

extension EnvironmentValues {
    /// Nil outside the chat transcript; rows then keep their own state.
    var chatRowDisclosure: ChatRowDisclosure? {
        get { self[ChatRowDisclosureKey.self] }
        set { self[ChatRowDisclosureKey.self] = newValue }
    }
}
