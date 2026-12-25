//
//  BotWorkBar.swift
//  Conduit
//
//  The bar over the composer in a Bot Chat and its workstreams' chats:
//  Main (the Bot Chat), the bot's workstreams by name, and All (its Work
//  list). Eric picked it on 2026-12-23 over the thin line under the title,
//  where a near miss scrolled the chat to its top, so that work is written
//  to in its own chat, a tap away, rather than through the Bot Chat. It
//  stays between jobs, with the last finished ones: `BotWorkBarList` says
//  what it lists. Main is the way from a workstream to its Bot Chat; Back
//  leaves the screen from either (Eric 2026-12-24).
//

import SwiftUI

/// Where the bar stands: the bot whose chat or workstream the transcript
/// draws, and that workstream's chat; nil in the Bot Chat itself.
struct BotWorkPlace: Equatable {
    let profile: String
    let openSession: String?
    let farDashboardID: UUID?
    let botName: String
    let picture: URL?
}

extension AppState {
    /// The Bot Chat or workstream the transcript draws, placed by the
    /// drawn chat's id: the open chat's id follows it by a few hundred
    /// milliseconds on an open (a device trace, #2458: a slide asked for
    /// by it came after the workstream's rows). `byOpenChatToo` places a
    /// chat the drawn id doesn't by the open chat, once that changed.
    func shownBotChat(byOpenChatToo: Bool) -> BotChatSwap.Shown {
        guard activeRoomSurface == nil else { return BotChatSwap.Shown() }
        let drawn = ChatView.drawnOrFallbackScrollSessionKey(in: self).sessionID
        let ids = chatOwnSessionIDs(for: drawn).union([drawn])
        let work = chatOnScreenWorkstream(forSession: ids) ?? (byOpenChatToo ? activeWorkstream : nil)
        let bot = onChatRuntimeValue(unreachable: farChatDashboardID.flatMap { farBot(named: ids, in: $0)?.name }) {
            botScopeProfile(forSessionIDs: ids, workspaceProfile: activeProfile)
        } ?? (byOpenChatToo ? chatBotChatProfile : nil)
        return BotChatSwap.Shown(botChat: bot, workstreamOf: work?.profile, workstream: work?.item.sessionID)
    }

    /// What a conversation screen starts from. One pushed for a Bot Chat on
    /// its way from a list starts from nothing: the chat under its cover is
    /// often that bot's workstream, left by Back, and the Bot Chat isn't a
    /// slide away from it there.
    var botChatShownAsScreenOpens: BotChatSwap.Shown {
        botChatCoverBot == nil ? shownBotChat(byOpenChatToo: true) : BotChatSwap.Shown()
    }

    /// Where the bar stands, nil for a chat that isn't a bot's or on a host
    /// without workstreams. By the drawn chat, so a name tapped is the one
    /// marked at once, not when its chat has opened.
    var botWorkPlace: BotWorkPlace? {
        guard activeRoomSurface == nil, chatServesBotWorkstreams else { return nil }
        let drawn = shownBotChat(byOpenChatToo: false)
        let open: (profile: String, session: String?)
        if let profile = drawn.workstreamOf {
            open = (profile, drawn.workstream)
        } else if let profile = drawn.botChat {
            open = (profile, nil)
        } else if chatScreenAwaitsAnotherChat {
            return nil
        } else if let workstream = activeWorkstream {
            open = (workstream.profile, workstream.item.sessionID)
        } else if let profile = chatBotChatProfile {
            open = (profile, nil)
        } else {
            return nil
        }
        let far = farChatDashboardID
        return BotWorkPlace(
            profile: open.profile,
            openSession: open.session,
            farDashboardID: far,
            botName: workBotDisplayName(profile: open.profile, work: chatBotWork, farDashboardID: far),
            picture: far.map { farAvatarURL(for: open.profile, on: $0) } ?? profileAvatarURL(for: open.profile)
        )
    }
}

/// Mounts the bar behind `.equatable()`: All's action is a closure, which
/// would otherwise draw the bar again with every redraw of the chat.
struct BotWorkBarGate: View, Equatable {
    /// What All opens here: the Work list, beside the chat or over it.
    struct All: Equatable {
        let isOpen: Bool
        let opensBeside: Bool
        @EqualityIgnored var toggle: () -> Void
    }

    @IdentityEquatable var appState: AppState
    @IdentityEquatable var work: BotWorkStore
    @OptionalIdentityEquatable var swapMotion: TranscriptSwapMotion?
    let place: BotWorkPlace
    /// Not while someone types on a phone; the bot's work is read on.
    let shows: Bool
    let all: All?

    var body: some View {
        BotWorkBar(appState: appState, work: work, swapMotion: swapMotion, place: place, shows: shows, all: all)
            // A new bar for another bot: names are measured by their
            // numbers, and every bot has a W1.
            .id("\(place.farDashboardID?.uuidString ?? "")\u{1F}\(place.profile)")
    }
}

struct BotWorkBar: View {
    /// Acted on, not observed: what the bar shows of it comes in `place`.
    let appState: AppState
    @ObservedObject var work: BotWorkStore
    let swapMotion: TranscriptSwapMotion?
    let place: BotWorkPlace
    let shows: Bool
    /// Nil in the classic shell, which has no Work list.
    let all: BotWorkBarGate.All?

    @Environment(\.v2Shell) private var shell
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var marksByShape
    /// Each name's width, by its workstream, and the row's.
    @State private var widths: [String: CGFloat] = [:]
    @State private var room: CGFloat = 0
    /// The row has been placed once: it moves from there, not to there.
    @State private var isPlaced = false
    /// A longer name is cut off there, so a second one shows beside it.
    @ScaledMetric(relativeTo: .footnote) private var longestName: CGFloat = 150
    /// The least of a name worth showing: its dot and a few letters.
    @ScaledMetric(relativeTo: .footnote) private var shortestName: CGFloat = 64

    /// The bar's height, all of it a name's to tap, and the row's soft end.
    static let height: CGFloat = 46
    private static let fade: CGFloat = 12

    var body: some View {
        let snapshot = work.snapshot(place.profile)
        // A stack, not a Group, so the read runs while nothing shows.
        VStack(spacing: 0) {
            let open = place.openSession.flatMap { work.workstream(forSession: [$0], of: place.profile)?.item }
            // Over a workstream's chat it stays with the bot's work turned
            // off too: Main is the way to its Bot Chat.
            if shows, let snapshot, open != nil || (snapshot.isOn && snapshot.stripText != nil) {
                let items = BotWorkBarList.items(snapshot.items, open: open)
                if all != nil || !items.isEmpty {
                    bar(items, names: BotWorkBarList.names(items, among: snapshot.items),
                        waiting: BotWorkBarList.waitingElsewhere(needsYouCount: snapshot.needsYouCount, shown: items))
                        .transition(.conduitSlide(edge: .bottom, reduceMotion: reduceMotion))
                }
            }
        }
        // A workstream's chat reads its bot's work itself in V2 (WorkstreamBar).
        .refreshesBotWork(
            profile: place.profile, farDashboardID: place.farDashboardID, enabled: place.openSession == nil || all == nil,
            readsAhead: true
        )
    }

    private func bar(_ items: [BotWorkItem], names: [String: String], waiting: Int) -> some View {
        HStack(spacing: 0) {
            mainButton
            if items.isEmpty { Spacer(minLength: 0) } else { row(items, names: names) }
            if let all { allButton(all, alone: items.isEmpty, waiting: waiting) }
        }
        .padding(.horizontal, 5)
        .conduitGlassSurface(cornerRadius: Self.height / 2)
        // One line of names; the Work list scales fully.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        // Clear of the composer and of the round call button beside it.
        .padding(.bottom, 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AppLocalization.string("Work (workstreams)", table: .bots))
        .accessibilityIdentifier("botWork.bar")
    }

    // MARK: - Main

    private var mainButton: some View {
        let isOpen = place.openSession == nil
        return Button(action: openMain) {
            HStack(spacing: 6) {
                ProfileAvatarView(
                    profile: place.profile, displayName: place.botName, url: place.picture, size: 25,
                    dashboardID: place.farDashboardID
                )
                Text(AppLocalization.string("Main", table: .bots))
            }
            .modifier(BotWorkBarName(isOpen: isOpen, leading: 6))
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .accessibilityLabel(Text(verbatim: "\(place.botName), \(AppLocalization.string("Main", table: .bots))"))
        .accessibilityHint(isOpen ? "" : AppLocalization.string("Back to \(place.botName)", table: .bots))
        .accessibilityAddTraits(isOpen ? .isSelected : [])
        .accessibilityIdentifier("botWork.main")
    }

    private func openMain() {
        guard place.openSession != nil else { return }
        Haptics.light()
        // The workstream's rows leave under the finger.
        if !shell.isSplit, !reduceMotion { swapMotion?.leave(.back) }
        appState.openCoordinator(profile: place.profile)
    }

    // MARK: - The workstreams

    private func row(_ items: [BotWorkItem], names: [String: String]) -> some View {
        let start = BotWorkBarList.start(
            widths: items.map { widths[$0.ref] ?? 0 },
            open: items.firstIndex { $0.sessionID == place.openSession },
            room: room - Self.fade,
            shortest: shortestName
        )
        let first = items[start.first].ref
        let before = items.prefix(start.first).reduce(0) { $0 + (widths[$1.ref] ?? 0) }
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(items, id: \.ref) { item in
                        let name = names[item.ref] ?? item.shownTitle
                        nameButton(item, name: name, cut: item.ref == first ? start.cut : nil, spare: start.tail)
                            // Measured on a copy nobody sees: the cut and
                            // the room to spare are worked out from the
                            // names' own widths, so they mustn't change them.
                            .background {
                                nameLabel(item, name: name)
                                    .fixedSize()
                                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths[item.ref] = $0 }
                                    .hidden()
                            }
                            .id(item.ref)
                    }
                    // Past the soft end.
                    Color.clear.frame(width: Self.fade, height: 1)
                }
                // One that finishes moves along to its new place, once the
                // row has been laid out.
                .reorderMotion(items.map(\.ref), reduceMotion: reduceMotion, holds: room == 0)
                // As far as the row needs to start on a whole name.
                .frame(minWidth: start.tail > 0 ? before + room : nil, alignment: .leading)
            }
            // A sideways scroll takes the height it's offered: only the names'.
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { room = $0 }
            .mask {
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: Self.fade)
                }
            }
            // At once too: the bar comes back after typing with the names
            // already measured, and its new row starts at the first of them.
            .onChange(of: "\(first)|\(Int(start.cut ?? 0))|\(Int(start.tail))|\(place.openSession ?? "")", initial: true) {
                withAnimation(isPlaced ? ConduitMotion.ease(reduceMotion: reduceMotion) : nil) {
                    proxy.scrollTo(first, anchor: .leading)
                }
                isPlaced = room > 0
            }
            .onDisappear { isPlaced = false }
        }
    }

    /// `cut`: the width it's cut to, nil at its own. `spare`: the row's room
    /// left over, for the open one's name when it's longer than the others'
    /// may be: cut short beside an empty space, it looked broken.
    private func nameButton(_ item: BotWorkItem, name: String, cut: CGFloat?, spare: CGFloat) -> some View {
        let isOpen = item.sessionID == place.openSession
        return Button {
            guard !isOpen else { return }
            Haptics.light()
            appState.openWorkstream(item, profile: place.profile, in: place.farDashboardID)
        } label: {
            nameLabel(item, name: name, spare: isOpen ? spare : 0).frame(width: cut, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(item.shownTitle), \(item.statusText)"))
        .accessibilityHint(isOpen ? "" : AppLocalization.string("Open \(item.ref)’s chat", table: .bots))
        .accessibilityAddTraits(isOpen ? .isSelected : [])
        .accessibilityIdentifier("botWork.name.\(item.ref)")
    }

    private func nameLabel(_ item: BotWorkItem, name: String, spare: CGFloat = 0) -> some View {
        let isFinished = !BotWorkBarList.isGoing(item) && item.status != "ready"
        return HStack(spacing: 6) {
            mark(item, isFinished: isFinished)
            AtMostWidth(width: longestName + spare) { Text(verbatim: name) }
        }
        .modifier(BotWorkBarName(isOpen: item.sessionID == place.openSession, isQuiet: isFinished))
    }

    /// A dot in its state's color while there's something to do or see, its
    /// symbol once it's over, and always with Differentiate Without Color.
    @ViewBuilder
    private func mark(_ item: BotWorkItem, isFinished: Bool) -> some View {
        if isFinished || marksByShape {
            Image(systemName: BotWorkLook.symbol(item))
                .scaledFont(.caption2.weight(.bold))
                .foregroundStyle(BotWorkLook.tint(item))
                .accessibilityHidden(true)
        } else {
            Circle()
                .fill(BotWorkLook.tint(item))
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
        }
    }

    // MARK: - All

    /// `alone`: with no name beside it (only resolved work, or a background
    /// process) it says what it's all of.
    private func allButton(_ all: BotWorkBarGate.All, alone: Bool, waiting: Int) -> some View {
        let whole = AppLocalization.string("All workstreams", table: .bots)
        return Button {
            Haptics.light()
            all.toggle()
        } label: {
            HStack(spacing: 5) {
                Text(alone ? whole : AppLocalization.string("All"))
                // A question the bot asked in its chat has no name here.
                if waiting > 0 { BotNeedsYouBadge(count: waiting, size: 18) }
            }
            .modifier(BotWorkBarName(isOpen: all.isOpen, isQuiet: true))
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .overlay(alignment: .leading) {
            Rectangle().fill(Color.primary.opacity(0.16)).frame(width: 1, height: 20)
        }
        .accessibilityLabel(whole)
        .accessibilityValue(waiting > 0 ? AppLocalization.string("\(Int(waiting)) needs you", table: .bots) : "")
        .accessibilityHint(AppLocalization.string("Shows this bot's work", table: .bots))
        .accessibilityIdentifier("botWork.all")
    }
}

/// One line of text at its own width, up to `width` or the room it's
/// offered. A sideways scroll offers its names no width, where a frame's
/// maximum alone may leave the text its whole length.
private struct AtMostWidth: Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        let whole = text.sizeThatFits(.unspecified)
        return CGSize(width: min(whole.width, width, proposal.width ?? .infinity), height: whole.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// A name in the bar: on a soft pill in gold while its chat is the open
/// one, and the bar's whole height to tap.
private struct BotWorkBarName: ViewModifier {
    let isOpen: Bool
    var isQuiet = false
    var leading: CGFloat = 9

    /// Dimmer than the names beside it and still easy to read: the system's
    /// secondary gray is 3.5 to 1 on the bar's glass, under the 4.5 small
    /// text needs.
    private static let quiet = Color.primary.opacity(0.62)

    func body(content: Content) -> some View {
        content
            .scaledFont(.footnote.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(isOpen ? Color.conduitAccent : isQuiet ? Self.quiet : Color.primary)
            .padding(.leading, leading)
            .padding(.trailing, 9)
            .frame(minHeight: 36)
            .background {
                if isOpen { Capsule().fill(Color.primary.opacity(0.12)) }
            }
            .frame(minHeight: BotWorkBar.height)
            .contentShape(Rectangle())
    }
}
