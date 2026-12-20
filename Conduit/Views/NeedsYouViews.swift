//
//  NeedsYouViews.swift
//  Conduit
//
//  Hermes is waiting on you (issue 1705): the banner over the main screen
//  when another chat starts waiting, and the Needs you list of every
//  profile's waiting chats. Both only open a chat at its card: an approval
//  is answered there, where the whole command shows.
//

import SwiftUI

/// "Atlas · Release prep · Approval needed", with Open, over whatever is on
/// screen. It never takes focus and goes by itself after a few seconds; the
/// wait stays on the profile chips and in the Needs you list.
struct NeedsYouBanner: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var store: NeedsYouStore
    @State private var showsList = false

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear.frame(width: 0, height: 0).allowsHitTesting(false)
            if let item = store.banner {
                banner(item)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .frame(maxWidth: 560)
                    .transition(.conduitSlide(edge: .top, reduceMotion: reduceMotion))
                    .task(id: item.id) {
                        UIAccessibility.post(notification: .announcement, argument: announcement(item))
                        // Cancelled (the banner moved over a call's screen, or
                        // went): the other banner keeps it.
                        do { try await Task.sleep(for: .seconds(NeedsYouStore.bannerSeconds)) } catch { return }
                        store.dismissBanner(item)
                    }
            }
        }
        .animation(reduceMotion ? ConduitMotion.settle : .snappy, value: store.banner)
        .sheet(isPresented: $showsList) {
            NeedsYouSheet(store: store)
                .foldAwareDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environmentObject(appState)
        }
    }

    private func announcement(_ item: NeedsYouItem) -> String {
        [NeedsYouRow.whose(item, appState), NeedsYouRow.title(item), item.kindLine].joined(separator: ", ")
    }

    private func banner(_ item: NeedsYouItem) -> some View {
        // Not counting the open chat's wait, whose card is on screen.
        // Another dashboard's copy of the open chat's wait (one Hermes saved
        // twice) counts as on screen by its chat, never by a room id, which
        // another host's room can share (issue 2631).
        // The banner's own wait under another spelling of its profile isn't
        // another (issue 2770).
        let others = store.everyItem.filter {
            !NeedsYouStore.sameWait($0, item) && !appState.isOpenChat($0)
        }.count
        return HStack(spacing: 10) {
            NeedsYouRow.picture(item, appState, size: 28)
                .overlay(alignment: .bottomTrailing) { NeedsYouDot(size: 9) }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(NeedsYouRow.whose(item, appState)) · \(NeedsYouRow.title(item))")
                    .scaledFont(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(verbatim: others > 0
                     ? "\(item.kindLine) · \(AppLocalization.string("\(Int(others)) more waiting"))"
                     : item.kindLine)
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            // One element for VoiceOver, which offers the text's tap as its
            // actions: the list when others wait too.
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityActions {
                if others > 0 {
                    Button(AppLocalization.string("Needs you")) {
                        store.dismissBanner(item)
                        showsList = true
                    }
                }
            }
            // The rest of the banner opens the list when others wait too.
            .onTapGesture {
                if others > 0 {
                    store.dismissBanner(item)
                    showsList = true
                } else {
                    appState.openNeedsYou(item)
                }
            }
            Button {
                Haptics.selection()
                appState.openNeedsYou(item)
            } label: {
                Text(AppLocalization.string("Open"))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .scaledFont(.subheadline.weight(.semibold))
            .accessibilityIdentifier("needsYou.banner.open")
            Button { store.dismissBanner(item) } label: {
                Image(systemName: "xmark")
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(AppLocalization.string("Dismiss")))
            .accessibilityIdentifier("needsYou.banner.dismiss")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        .conduitGlassSurface(cornerRadius: 18, tint: Color.conduitAttention.opacity(0.10))
        .accessibilityElement(children: .contain)
    }
}

/// The amber dot of a wait: the same color as a chat row's Approve and the
/// filter's dot, apart from the gold unread dot.
struct NeedsYouDot: View {
    var size: CGFloat = 9

    var body: some View {
        Circle()
            .fill(Color.conduitAttention)
            .frame(width: size, height: size)
            .overlay { Circle().strokeBorder(Color.black.opacity(0.35), lineWidth: 1) }
    }
}

/// A profile chip's count of waiting chats.
struct NeedsYouCountBadge: View {
    @Environment(\.colorScheme) private var colorScheme
    let count: Int

    static func foregroundColor(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? .black : .white
    }

    var body: some View {
        // Fixed size: a badge on a fixed-size profile picture, as the unread dot.
        Text(verbatim: count > 9 ? "9+" : "\(count)")
            .font(.system(size: 10, weight: .bold).monospacedDigit())
            .foregroundStyle(Self.foregroundColor(for: colorScheme))
            .padding(.horizontal, 4)
            .frame(minWidth: 16, minHeight: 16)
            .background(Capsule().fill(Color.conduitAttention))
            .overlay { Capsule().strokeBorder(Color.black.opacity(0.35), lineWidth: 1) }
            .fixedSize()
    }
}

/// Every chat Hermes waits on the user in, every profile's, newest first.
/// A row opens its chat at the card.
struct NeedsYouSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var store: NeedsYouStore

    var body: some View {
        NavigationStack {
            ZStack {
                ConduitBackdrop()
                List {
                    if store.everyItem.isEmpty {
                        ContentUnavailableView(
                            AppLocalization.string("Nothing needs you", table: .chat),
                            systemImage: "checkmark.circle",
                            description: Text(AppLocalization.string("When Hermes waits on your approval or answer in any chat, it shows here.", table: .chat))
                        )
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else {
                        ForEach(store.everyItem) { item in
                            Button {
                                Haptics.selection()
                                dismiss()
                                appState.openNeedsYou(item)
                            } label: {
                                NeedsYouRow(item: item)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint(appState.needsYouOpensViaSwitch(item)
                                // Another combined dashboard's: the whole app moves there.
                                ? (!item.revealsCard
                                   ? AppLocalization.string("Switches to that dashboard and opens the chat", table: .chat)
                                   : AppLocalization.string("Switches to that dashboard and opens the chat at its card", table: .chat))
                                : item.asked != nil
                                ? AppLocalization.string("Opens the chat that asked", table: .chat)
                                : item.kind == .workstream
                                ? AppLocalization.string("Opens that workstream's chat", table: .chat)
                                : item.roomID == nil
                                ? AppLocalization.string("Opens the chat at its card", table: .chat)
                                : AppLocalization.string("Opens this group chat."))
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .listStyle(.insetGrouped)
                // A row eases in as it arrives and out once it's answered.
                .reorderMotion(store.everyItem.map(\.id), reduceMotion: reduceMotion)
            }
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                ConduitSheetHeader(title: AppLocalization.string("Needs you"), close: { dismiss() })
            }
        }
        // Fresh while it's up, whichever screen opened it.
        .task { await appState.refreshNeedsYou() }
    }
}

/// One waiting chat: its profile, title, what it waits on and since when,
/// as a Work panel card's head reads.
struct NeedsYouRow: View {
    @EnvironmentObject private var appState: AppState
    let item: NeedsYouItem

    static func title(_ item: NeedsYouItem) -> String {
        item.title.isEmpty ? AppLocalization.string("Untitled chat") : item.title
    }

    /// Whose wait it is: the profile's name here, or on another combined
    /// dashboard its roster's bot name with the dashboard (the names and
    /// pictures this dashboard keeps are its own profiles').
    @MainActor
    static func whose(_ item: NeedsYouItem, _ appState: AppState) -> String {
        guard let dashboardID = item.dashboardID, dashboardID != appState.dashboardIDOnScreen else {
            return appState.profileDisplayName(item.profile)
        }
        let dashboard = appState.combinedDashboardBadge(dashboardID)?.name ?? ""
        guard !dashboard.isEmpty else { return appState.sessionsBotName(item.profile, on: dashboardID) }
        return item.profile == "default" ? dashboard : "\(dashboard) · \(appState.sessionsBotName(item.profile, on: dashboardID))"
    }

    /// The profile's picture, or on another combined dashboard the one saved
    /// on this phone (else its starter face) with that dashboard's badge.
    @MainActor @ViewBuilder
    static func picture(_ item: NeedsYouItem, _ appState: AppState, size: CGFloat) -> some View {
        if let dashboardID = item.dashboardID, dashboardID != appState.dashboardIDOnScreen {
            ProfileAvatarView(
                profile: item.profile,
                displayName: appState.sessionsBotName(item.profile, on: dashboardID),
                url: appState.farAvatarURL(for: item.profile, on: dashboardID),
                size: size,
                dashboardID: dashboardID
            )
                .overlay(alignment: .topLeading) {
                    CombinedDashboardBadge(dashboardID: dashboardID, size: size * 0.55)
                        .offset(x: -size * 0.15, y: -size * 0.15)
                }
        } else {
            ProfileAvatarView(
                profile: item.profile,
                displayName: appState.profileDisplayName(item.profile),
                url: appState.profileAvatarURL(for: item.profile),
                size: size
            )
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Self.picture(item, appState, size: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: Self.title(item))
                        .scaledFont(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    // A host that sent no time: no age to show.
                    if item.since != .distantPast {
                        Text(item.since, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                HStack(spacing: 6) {
                    NeedsYouDot(size: 7)
                    Text(verbatim: "\(Self.whose(item, appState)) · \(item.kindLine)")
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(Color.conduitAttention)
                        .lineLimit(1)
                }
                if !item.summary.isEmpty {
                    Text(verbatim: item.summaryLine)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// The Needs you entry of the Chats and drawer menus. It watches the store
/// itself: another combined dashboard's first wait brings it, on a
/// dashboard whose own plugin keeps no list, with nothing else redrawing.
struct NeedsYouMenuEntry: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var store: NeedsYouStore
    let open: () -> Void

    /// Whether it last drew its button. Tests read it.
    static var lastShown: Bool?

    var body: some View {
        // Any change of the store redraws it, whatever it reads.
        let shown = appState.offersNeedsYouList
        let _ = (Self.lastShown = shown)
        if shown {
            Button {
                Haptics.selection()
                open()
            } label: {
                Label(AppLocalization.string("Needs you"), systemImage: "exclamationmark.bubble")
            }
        }
    }
}

/// The question the open chat's bot asked that waits past its turn
/// (work_propose, or a clarify kept after it ran out; plugin 0.189.0+),
/// over the transcript: answered here with a tap, as on the Work panel,
/// and one with no choices in a message below. The oldest shows first;
/// the next comes once it's answered.
struct ChatAskedQuestionBar: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var store: NeedsYouStore
    @ObservedObject var botWork: BotWorkStore

    /// The open chat's questions, oldest first.
    @MainActor
    static func questions(_ items: [NeedsYouItem], in appState: AppState) -> [NeedsYouItem] {
        items.filter { $0.asked != nil && appState.isOpenChat($0) }.sorted { $0.since < $1.since }
    }

    /// The open chat's questions from the dashboard it belongs to, oldest first.
    @MainActor
    static func questions(in store: NeedsYouStore, for appState: AppState) -> [NeedsYouItem] {
        let items = appState.farChatDashboardID.map { store.otherDashboards[$0] ?? [] } ?? store.items
        return questions(items, in: appState)
    }

    var body: some View {
        let waiting = Self.questions(in: store, for: appState)
        if let item = waiting.first, let question = item.asked {
            let acting = botWork.isActing(question.id, profile: item.profile)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(question.headline)
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(Color.conduitAttention)
                    Spacer(minLength: 4)
                    if waiting.count > 1 {
                        Text(AppLocalization.string("\(waiting.count - 1) more waiting"))
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Text(BotWorkLook.rendered(question.text))
                    .scaledFont(.footnote)
                    .foregroundStyle(Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let state = question.goingAhead ? question.stateText : nil {
                    Text(state)
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                if question.answersInWords && !question.canAnswerInOwnWords {
                    Text(AppLocalization.string("Answer it below, in your own words.", table: .chat))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                } else if !question.answersInWords {
                    BotQuestionAnswerButtons(question: question) { given in
                        Task { await appState.actOnChatRuntime { await appState.answerBotQuestion(question, profile: item.profile, with: given) } }
                    }
                    .disabled(acting || !appState.chatIsConnected)
                }
                if question.canAnswerInOwnWords {
                    BotQuestionOwnWordsField(question: question, disabled: acting || !appState.chatIsConnected) { text in
                        var sent = false
                        await appState.actOnChatRuntime {
                            sent = await appState.answerBotQuestion(question, profile: item.profile, with: .words(text))
                        }
                        return sent
                    }
                    // A draft belongs to its question: the next one gets an empty field.
                    .id("\(appState.farChatDashboardID?.uuidString ?? "")/\(item.profile)/\(question.id)")
                }
                if question.canDismiss {
                    BotQuestionDismissButton {
                        Task { await appState.actOnChatRuntime { await appState.answerBotQuestion(question, profile: item.profile, with: .dismiss) } }
                    }
                    .disabled(acting || !appState.chatIsConnected)
                }
                if let refusal = botWork.refusal(item.profile, ref: question.id) {
                    Text(refusal)
                        .scaledFont(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(12)
            // The orange of a "Needs you" card, on the screen's own colour so
            // the transcript doesn't show through.
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.orange.opacity(0.09)))
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.background))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 1))
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 4)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat.askedQuestion.\(question.id)")
        }
    }
}
