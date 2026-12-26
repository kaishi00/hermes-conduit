//
//  KeptCards.swift
//  Conduit
//
//  A card of a reply kept as a Live Page (docs/FEATURE_MAP.md: Cards Hermes
//  shows, Pages): a page of kind "card", whose versions are the card's
//  markup, so it's drawn as the card it was in the chat. Its live values
//  are asked again on the host when it opens, every few minutes while it's
//  open and on Reload, and what the user sets in it is kept in the page's
//  own data. Conduit for desktop does the same (desktop
//  src/renderer/src/components/LivePages.tsx, KeptCardView).
//

import SwiftUI

/// A card page's version as the host compiled it (`GET /pages/{id}/card`).
struct KeptCard: Equatable {
    /// Its card, nil when this Conduit can't draw it, and its Markdown then.
    let shown: ReplyCard
    let version: Int
    /// When its live values were last asked.
    let refreshedAt: Date?
    /// The values the host couldn't have this time, which show as they last were.
    let problems: [String]

    /// Whether anything in it comes from a tool's answer.
    var isLive: Bool { !shown.filled.isEmpty }

    init?(_ raw: [String: Any]) {
        guard let json = raw["card"] as? [String: Any], json["type"] as? String == RichCard.Kind.composed.rawValue,
              let version = (raw["version"] as? NSNumber)?.intValue else { return nil }
        shown = ReplyCard(markup: raw["markup"] as? String ?? "", card: RichCard(normalized: json, id: 0),
                          markdown: raw["markdown"] as? String ?? "", filled: Self.texts(raw["filled"]))
        self.version = version
        refreshedAt = PagesClient.date(raw["refreshed_at"])
        problems = Self.texts(raw["problems"])
    }

    private static func texts(_ value: Any?) -> [String] {
        (value as? [Any] ?? []).compactMap { $0 as? String }
    }
}

extension PagesClient {
    /// The plugin keeps cards as pages.
    static let cardsCapability = "card-pages"
    /// How long a card page's live values are good for before it asks again.
    static let cardFreshFor: TimeInterval = 300
    /// What the user set in a card page, in the page's data: a list as POST
    /// /boards/card-state takes.
    static let cardStateKey = "card-state"

    /// Through a chat's own dashboard, its bridge taken as each request goes.
    static func through(profile: String, exports: Bool = false, bridge: @escaping @MainActor () -> DashboardTicketBridge?) -> PagesClient {
        PagesClient(profile: profile, request: { path, method, body in
            guard let bridge = bridge() else { throw DashboardTicketBridgeError.notReady }
            return try await bridge.requestJSON(path: path, method: method, body: body,
                                                timeoutMilliseconds: method == "GET" ? 30_000 : 20_000)
        }, exports: exports)
    }

    /// Where a card page keeps what the user sets in it. One shown
    /// `readOnly` starts from what's kept and saves nothing.
    func cardState(_ id: String, key: String, readOnly: Bool) -> RichCardStateAccess {
        RichCardStateAccess(
            read: {
                guard let data = try? await self.data(id) else { return nil }
                return data[Self.cardStateKey].map { [key: $0] } ?? [:]
            },
            save: { body in
                guard !readOnly else { return true }
                guard let state = body["state"] else { return false }
                return (try? await self.setData(id, key: Self.cardStateKey, value: state)) != nil
            })
    }
}

/// How a card in a chat is kept as a page: nil where it can't be (the saved
/// copy, a plugin without "card-pages").
struct CardKeeping {
    let client: PagesClient
    /// The chat's ids, so the same card kept again is the same page.
    let sessionIDs: [String]
}

/// Under a reply's finished card: keeps it as a Live Page, and once kept it's the button that opens it.
/// The same card kept again is the same page, with a new version when Hermes
/// changed it since, so the button needn't know whether it was kept before.
struct KeepCardButton: View {
    let markup: String
    let keeping: CardKeeping

    @State private var kept: PageSummary?
    @State private var isKeeping = false
    @State private var failed = false
    /// The page open full screen, whatever the card is written as meanwhile.
    @State private var opened: PageSummary?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if let kept { opened = kept } else { keep() }
            } label: {
                Text(kept == nil ? AppLocalization.string("Keep as Live Page", table: .chat)
                     : AppLocalization.string("Open Live Page", table: .chat))
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(Color.conduitAccent)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isKeeping)
            .accessibilityIdentifier("livePages.keepCard")
            if failed {
                Text(AppLocalization.string("Couldn’t keep the card. Try again.", table: .chat))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        // Written again (a settled reply's filled values), it may be a newer version.
        .onChange(of: markup) { _, _ in
            kept = nil
            failed = false
        }
        .sheet(item: $opened) { PageViewerSheet(summary: $0, client: keeping.client) }
    }

    private func keep() {
        isKeeping = true
        failed = false
        Task { @MainActor in
            defer { isKeeping = false }
            do {
                kept = try await keeping.client.keep(markup, sessionIDs: keeping.sessionIDs).summary
                Haptics.success()
            } catch {
                failed = true
            }
        }
    }
}

/// A card page's card, in the viewer and in a reply: its code runs, what the
/// user sets is the page's, and its send and tap buttons have no chat to go
/// to, so they're left out.
struct KeptCardView: View {
    @ObservedObject var model: PageViewerModel

    @State private var drawn = DrawnCard()
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @Environment(\.gatewayMediaFiles) private var gatewayMediaFiles

    /// The page as its card's memory of what's typed knows it. A reload
    /// starts it over, on what the host keeps now.
    private var place: String {
        ["page", gatewayMediaFiles?.dashboardID?.uuidString ?? "", model.client.profile, "\(model.id)|\(model.reloads)|\(model.isOlder ? "\(model.card?.version ?? 0)" : "")"]
            .joined(separator: "\u{1F}")
    }

    private func context(_ card: RichCard) -> RichCardActionContext {
        var context = RichCardActionContext(sessionIDs: [], chat: place, canSend: false, composer: nil, send: { _ in }, tap: nil)
        context.sends = false
        let json = (try? JSONSerialization.jsonObject(with: Data(card.normalizedJSON.utf8))) as? [String: Any] ?? [:]
        context.cardState = model.client.cardState(model.id, key: CardCode.stateKey(json), readOnly: model.isOlder)
        return context
    }

    var body: some View {
        if let kept = model.card {
            VStack(alignment: .leading, spacing: 8) {
                if let card = kept.shown.card {
                    let written = ReplyCards.unfilled(kept.shown.markup)
                    // New live values are the same card, grown from the one before them: what the user moved stays.
                    RichComposedCard(card: card, growing: written, whole: written, filled: kept.shown.filled)
                        .environment(\.richCardActions, context(card))
                        .environment(\.richCardHostDashboard, gatewayMediaFiles?.dashboardID)
                        .environment(\.drawnCard, drawn)
                    ExportCardMenu(title: card.title, drawn: drawn, access: model.client.exports ? .through(model.client) : nil)
                } else {
                    RichBoardMarkdown(markdown: kept.shown.markdown)
                }
                if kept.isLive, let asked = kept.refreshedAt {
                    Text(AppLocalization.string("Updated \(asked.formatted(.relative(presentation: .named).locale(AppLocalization.formattingLocale)))"))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                if model.hasStaleValues {
                    Text(AppLocalization.string("Some values couldn’t be updated, so they show as they last were.", table: .chat))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .task(id: model.reloads) {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(PagesClient.cardFreshFor))
                    if !Task.isCancelled { await model.refreshValues(maxAge: PagesClient.cardFreshFor) }
                }
            }
        }
    }
}

/// A card page a reply shows (`::page{id=…}`): the card itself, and its
/// viewer full screen.
struct KeptCardBlock: View {
    let listsAll: AppState?
    @StateObject private var model: PageViewerModel
    @State private var isOpen = false
    @State private var height: CGFloat?

    init(directive: PageDirective, client: PagesClient, listsAll: AppState?) {
        self.listsAll = listsAll
        _model = StateObject(wrappedValue: PageViewerModel(
            id: directive.id, client: client, title: AppLocalization.string("Live Page", table: .chat), version: directive.version))
    }

    var body: some View {
        Group {
            if isOpen {
                // Full screen has the card meanwhile, so its code doesn't run twice.
                Color.clear.frame(height: height)
            } else if model.card != nil {
                VStack(alignment: .leading, spacing: 0) {
                    KeptCardView(model: model)
                    Button { isOpen = true } label: {
                        Text(AppLocalization.string("Open full screen"))
                            .scaledFont(.caption.weight(.semibold))
                            .foregroundStyle(Color.conduitAccent)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            } else if let failure = model.failure {
                PageUnavailableCard(reason: .read(model.isGone ? .gone : .failed(failure))) { Task { await model.load() } }
            } else {
                Text(AppLocalization.string("Loading…"))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task { if model.card == nil { await model.load() } }
        .sheet(isPresented: $isOpen, onDismiss: {
            // What was set full screen shows here too; its values were just asked.
            Task { await model.load(reloading: true, maxAge: PagesClient.cardFreshFor) }
        }) {
            PageViewerSheet(kept: model, listsAll: listsAll)
        }
    }
}
