//
//  HTMLPreviewBlock.swift
//  Conduit
//
//  Hermes' `::preview{file="…"}` transcript directive: the agent writes an
//  HTML file on its host (a chart, a small dashboard) and asks for it to be
//  shown inside the reply. Hermes Desktop draws it in a sandboxed frame;
//  Conduit draws it in a web page the same way MarkupBlock draws diagrams.
//
//  The file comes from the host through the authenticated dashboard (the
//  same read MEDIA: files use). The page runs the file's own scripts, since
//  charts need them, but it keeps nothing (no cookies or storage survive
//  the page), can't reach the app beyond reporting its height, and can't
//  navigate: a tapped link opens in the browser instead. In the message the
//  page takes no touches, so the chat scrolls over it; a tap opens it full
//  screen, where it is interactive.
//
//  A path that isn't HTML, a file the host won't send, or a page that never
//  measures itself falls back to the ordinary file card.
//

import SwiftUI
import UIKit
import WebKit

/// An agent's HTML file drawn in the message.
struct HTMLPreviewBlock<Fallback: View>: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let path: String
    let gatewayMediaDataURL: ((String) async -> String?)?
    /// False while the streaming reply may still be writing this line; the
    /// file is often still being written too.
    var isComplete = true
    /// HTML the reply wrote itself (ReplyHTML), drawn in place of a file;
    /// `path` is unused then.
    var written: String? = nil
    /// A Live Page the reply shows (`::page{id=…}`), read through the
    /// chat's pages routes and given its storage; `path` is unused then.
    var hosted: HostedPage? = nil
    /// The file card shown when the page can't be drawn.
    @ViewBuilder let fallback: () -> Fallback

    @Environment(\.markupDrawsInPlace) private var drawsInPlace
    @Environment(\.colorScheme) private var colorScheme
    /// Whether this transcript offers the page's controls in place (#3578).
    @Environment(\.inlinePreviewInteractionEnabled) private var inlineInteractionEnabled
    /// The chat this page belongs to, so its Done bar is only this chat's.
    @Environment(\.inlinePreviewOwner) private var interactionOwner
    /// Scopes where the page's height is kept across launches; nil (a
    /// surface that sets no resolver) keeps it by path alone.
    @Environment(\.gatewayMediaFiles) private var gatewayMediaFiles
    /// The one page a chat is touching in place, shared by every preview.
    @ObservedObject private var interaction = InlinePreviewInteraction.shared
    /// This page's name in that one-at-a-time mode.
    @State private var interactionID = UUID()
    @State private var state: LoadState = .loading
    /// The room the card holds and the height it has taken (#1238).
    @StateObject private var cardHeight = ChatCardHeight()
    /// Counts the file's loads; each page reports under its own number.
    @State private var load = 0
    /// The page the sheet shows, kept apart from `state` so a reload
    /// underneath doesn't blank an open sheet. The sheet is presented by
    /// this value itself: a flag beside it let the sheet build before it
    /// saw the page and open blank, as What's New did (#1227).
    @State private var sheetPage: SheetPage?
    /// The page measured taller than a message shows; its foot fades so it
    /// reads as continuing full screen.
    @State private var isCut = false
    /// A Live Page's title, once its page on the host is read.
    @State private var hostedTitle: String?
    /// The files a Live Page opens (`window.hermes.openFile`).
    @StateObject private var pageFiles = PageFiles()
    @State private var hostedFailure: HTMLPreviewDocuments.Failure?
    @State private var retries = 0

    struct SheetPage: Identifiable {
        let id = UUID()
        let html: String

        init(html: String) {
            self.html = html
        }

        /// The page a tap opens: the loaded file, or none while it loads or
        /// has fallen back.
        init?(_ state: LoadState) {
            guard case .loaded(let html) = state else { return nil }
            self.html = html
        }
    }

    enum LoadState: Equatable {
        case loading
        case loaded(String)
        case unavailable
    }

    /// How long a page may take to measure itself before the block gives
    /// up on it and shows the file card.
    static var drawTimeout: Duration { .seconds(20) }

    private var draws: Bool { isComplete && drawsInPlace }
    private var isDrawn: Bool { cardHeight.isDrawn(load) }
    private var offersInlineInteraction: Bool { inlineInteractionEnabled && isDrawn }
    private var isInteractive: Bool {
        offersInlineInteraction && interaction.active == interactionID && interaction.owner == interactionOwner
    }
    private var isMeasuring: Bool {
        if case .loaded = state { return !isDrawn }
        return false
    }
    /// Where the page's height is kept across launches: by the file on the
    /// connected Hermes, so another server's same-named file never lends
    /// its height.
    private var heightKey: String {
        if let written { return "page|" + Self.digest(written) }
        if let hosted {
            // Scoped to the connected Hermes and the chat's profile, as a file's is.
            let page = "pages/" + hosted.id + (hosted.version.map { "/v\($0)" } ?? "")
            return "livepage|" + (gatewayMediaFiles?.imageCacheKey(forMediaPath: page) ?? page)
        }
        return "preview|" + (gatewayMediaFiles?.imageCacheKey(forMediaPath: path) ?? path)
    }
    private var name: String {
        if written != nil { return AppLocalization.string("Page", table: .chat) }
        if hosted != nil { return hostedTitle ?? AppLocalization.string("Live Page", table: .chat) }
        return path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path
    }

    /// A page's own name for its kept height, the same on every launch
    /// (FNV-1a over its bytes, and its length).
    static func digest(_ html: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in html.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16) + "-" + String(html.utf8.count)
    }

    var body: some View {
        Group {
            // A settled reply that still shows sources (a very large one
            // while it streams) shows the file card rather than waiting, and
            // so does a surface with no way to read the file, from its first
            // frame.
            if state == .unavailable || (isComplete && !drawsInPlace)
                || (draws && gatewayMediaDataURL == nil && written == nil && hosted == nil) {
                if hosted != nil, draws {
                    PageUnavailableCard(reason: .read(hostedFailure ?? .unreachable)) {
                        HTMLPreviewDocuments.shared.retry(heightKey)
                        state = .loading
                        retries += 1
                    }
                } else {
                    fallback()
                }
            } else {
                card
            }
        }
        .task(id: LoadKey(path: written != nil || hosted != nil ? heightKey : path, draws: draws, retries: retries)) {
            await loadDocument()
        }
        // On the block, not the card: a page that falls back to the file
        // card while the sheet is open leaves the sheet up.
        .sheet(item: $sheetPage) { page in
            if let hosted {
                // Full screen with its versions, Share and Reload.
                PageViewerSheet(page: hosted, title: name, html: page.html, listsAll: gatewayMediaFiles?.currentAppState)
            } else {
                HTMLPreviewSheet(name: name, html: page.html)
            }
        }
        .showsPageFiles(pageFiles)
        // Scrolled away or the chat left: the page is static when it next
        // shows, never a hidden page that still takes touches.
        .onDisappear { endInteraction() }
        // A row reused for another chat is static even when its id and page
        // are the same.
        .onChange(of: interactionOwner) { endInteraction() }
    }

    private var card: some View {
        let room = cardHeight.frameHeight(
            reserving: TranscriptPictureMemory.height(for: heightKey) ?? HTMLPreviewPage.placeholderHeight
        )
        return VStack(alignment: .leading, spacing: 10) {
            header
            // The page's room, held from the card's first frame: the file
            // loading, the page drawing and a reload all happen inside it,
            // and it changes only when the page has measured itself
            // (ChatCardHeight).
            ZStack {
                if case .loaded(let html) = state {
                    page(html, room: room)
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        // A page the reply is still writing draws once it's done.
                        if written != nil, !isComplete {
                            Text("Drawing the page when it's finished…")
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Loading preview…")
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: room)
        }
        .padding(12)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Color.secondary.opacity(0.20), lineWidth: 1) }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Label {
                Text(verbatim: name).lineLimit(1).truncationMode(.middle)
            } icon: {
                Image(systemName: "chart.xyaxis.line")
            }
            .scaledFont(.caption2.monospaced().weight(.semibold))
            .foregroundStyle(.secondary)
            // The spinner over a measuring page isn't read out; say it here
            // (before the page loads, the loading row says it). Once
            // measured, the page element carries the name and the action.
            .accessibilityValue(isMeasuring ? Text("Loading preview…") : Text(verbatim: ""))
            .accessibilityHidden(isDrawn)
            Spacer()
            if isDrawn {
                if offersInlineInteraction {
                    Button {
                        if isInteractive {
                            endInteraction()
                        } else {
                            beginInteraction()
                        }
                    } label: {
                        Text(isInteractive ? LocalizedStringKey("Done") : LocalizedStringKey("Interact"))
                            .scaledFont(.caption2.weight(.semibold))
                    }
                    .tint(.conduitAccent)
                    .accessibilityLabel(Text(isInteractive ? LocalizedStringKey("Done") : LocalizedStringKey("Interact")))
                    .accessibilityHidden(true)
                }
                Button {
                    openFullScreen()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .scaledFont(.caption2.weight(.semibold))
                }
                .tint(.conduitAccent)
                .accessibilityLabel(Text("Open full screen"))
                .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private func page(_ html: String, room: CGFloat) -> some View {
        let light = colorScheme == .light
        let drawn = isDrawn
        let load = self.load
        let heightKey = self.heightKey
        HTMLPreviewWebView(
            html: HTMLPreviewPage.framed(html, theme: HTMLPreviewTheme(light: light), presentation: .inline,
                                         storage: hosted != nil),
            interactive: isInteractive,
            onHeight: { height in
                let clamped = HTMLPreviewPage.clampedInlineHeight(height)
                isCut = HTMLPreviewPage.isCutInline(height)
                TranscriptPictureMemory.rememberHeight(clamped, for: heightKey)
                cardHeight.pageMeasured(clamped, page: load)
            },
            // WebKit kept ending the page's process: the file card instead
            // of a blank frame.
            onFailed: { fallBack() },
            // A coordinator-driven reload (a theme change, a WebKit
            // termination) starts static, as a file read does.
            onWillReload: endInteraction,
            storage: hosted?.storage,
            openFile: opensFile
        )
        // The page lays out in a phone-sized frame, never the card's room:
        // one sized by the screen (100vh, a chat mockup's full-height
        // column) measured the room it was given and shrank with it, drawn
        // squashed (Eric 2026-11-08). The card shows its top `room` points.
        .frame(height: HTMLPreviewPage.inlineLayoutHeight(room: room), alignment: .top)
        .frame(height: room, alignment: .top)
        .clipped()
        .opacity(drawn ? 1 : 0)
        .modifier(CutFootFade(isCut: isCut))
        .overlay {
            if drawn, !isInteractive {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { openFullScreen() }
            } else if !drawn {
                ProgressView()
            }
        }
        .task(id: load) {
            // A page that never reports (WebKit stalled, the file isn't
            // really a page) turns into the file card.
            try? await Task.sleep(for: Self.drawTimeout)
            guard !Task.isCancelled, !cardHeight.isDrawn(load) else { return }
            fallBack()
        }
        .modifier(PreviewPageAccessibility(
            name: name,
            offersInteract: offersInlineInteraction,
            isInteractive: isInteractive,
            openFullScreen: openFullScreen,
            beginInteraction: beginInteraction,
            endInteraction: endInteraction
        ))
        .accessibilityHidden(!drawn)
    }

    /// A Live Page's `window.hermes.openFile`; no other page has it.
    private var opensFile: PageStorageHandler.OpenFile? {
        guard let hosted else { return nil }
        return { path in await pageFiles.open(path, client: hosted.client, files: gatewayMediaFiles) }
    }

    private func beginInteraction() {
        guard offersInlineInteraction else { return }
        interaction.begin(interactionID, owner: interactionOwner)
    }

    private func endInteraction() {
        interaction.end(interactionID)
    }

    private func openFullScreen() {
        endInteraction()
        guard let page = SheetPage(state) else { return }
        // A file still on its way doesn't wait under the full screen.
        pageFiles.leave()
        sheetPage = page
    }

    private func loadDocument() async {
        // A page being read again or replaced starts static.
        endInteraction()
        guard draws else {
            state = .loading
            return
        }
        // Written in the reply: nothing to read.
        if let written {
            // Past what a file page may be, it shows as its source, as a file that large shows its card.
            guard written.utf8.count <= HTMLPreviewPage.maximumDocumentBytes else {
                state = .unavailable
                return
            }
            if state != .loaded(written) { show(written) }
            return
        }
        if let hosted {
            hostedTitle = nil
            // Fetch in parallel, but apply the title after the HTML so a
            // definitive removal also wins over a still-fresh cached page.
            async let metadata = hosted.client.meta(hosted.id)
            await loadHosted(hosted)
            do {
                let meta = try await metadata
                guard !Task.isCancelled else { return }
                hostedTitle = meta.summary.title
            } catch PagesClient.Failure.gone {
                guard !Task.isCancelled else { return }
                HTMLPreviewDocuments.shared.markGone(heightKey)
                hostedFailure = .gone
                fallBack()
            } catch {}
            return
        }
        guard let gatewayMediaDataURL else {
            state = .unavailable
            return
        }
        // A row scrolled back into view shows the page it read moments
        // ago at once, and reads the file again only once that copy is
        // `HTMLPreviewDocuments.freshFor` old, so a file the agent rewrote
        // for a later reply still shows its new version. Each appearance
        // used to read and decode the file again (issue 1961).
        let documents = HTMLPreviewDocuments.shared
        let key = heightKey
        let files = gatewayMediaFiles
        // Said why a read found nothing where the row's files can say it.
        let read: () async -> GatewayMediaRead = {
            if let files { return await files.read(for: path) }
            return await gatewayMediaDataURL(path).map(GatewayMediaRead.dataURL) ?? .gone
        }
        if let kept = documents.kept(key) {
            if state != .loaded(kept.html) { show(kept.html) }
            guard !documents.isFresh(kept) else { return }
            let html = await documents.read(key, fetch: read)
            guard !Task.isCancelled else { return }
            // The file is gone or can't be read any more: the file card,
            // as for a page never kept, rather than a dead file's page
            // (issue 2003). One Hermes couldn't be asked for just now keeps
            // its page, and the next appearance asks again (issue 2015).
            guard let html else {
                if documents.kept(key) == nil { fallBack() }
                return
            }
            if html != kept.html { show(html) }
            return
        }
        // The card keeps its room meanwhile, and a block showing its file
        // card keeps that until the file reads.
        let showsFileCard = state == .unavailable
        if !showsFileCard { state = .loading }
        load += 1
        isCut = false
        cardHeight.pageReplaced()
        let html = await documents.read(key, fetch: read)
        guard !Task.isCancelled else { return }
        guard let html else {
            if !showsFileCard { fallBack() }
            return
        }
        // A block showing its file card turns back into the card.
        state = .loaded(html)
    }

    /// A Live Page's current HTML (or the version the reply named), kept
    /// and shared as a file's page is. One the host no longer has shows the
    /// card that says so.
    private func loadHosted(_ hosted: HostedPage) async {
        let documents = HTMLPreviewDocuments.shared
        let key = heightKey
        hostedFailure = nil
        let kept = documents.kept(key)
        if let kept {
            if state != .loaded(kept.html) { show(kept.html) }
            guard !documents.isFresh(kept) else { return }
        } else {
            state = .loading
        }
        let answer = await documents.read(key, page: {
            do {
                let html = try await hosted.client.html(hosted.id, version: hosted.version)
                guard html.utf8.count <= HTMLPreviewPage.maximumDocumentBytes else { return .failure(.tooLarge) }
                return .success(html)
            } catch PagesClient.Failure.gone {
                return .failure(.gone)
            } catch PagesClient.Failure.tooLarge {
                return .failure(.tooLarge)
            } catch {
                return .failure(.failed(String(PagesListModel.describe(error).prefix(512))))
            }
        })
        guard !Task.isCancelled else { return }
        switch answer {
        case .success(let html):
            if state != .loaded(html) { show(html) }
        case .failure(let reason):
            if reason != .gone, kept != nil { return }
            hostedFailure = reason
            fallBack()
        }
    }

    /// Draws `html` as a new page, measured afresh.
    private func show(_ html: String) {
        endInteraction()
        load += 1
        isCut = false
        cardHeight.pageReplaced()
        state = .loaded(html)
    }

    /// The page can't be drawn: the file card takes the card's place.
    private func fallBack() {
        endInteraction()
        state = .unavailable
    }

    /// The page is one stop while it is static, and its own controls while
    /// it is interactive, so VoiceOver can reach them without losing the
    /// full-screen action in the static card.
    private struct PreviewPageAccessibility: ViewModifier {
        let name: String
        let offersInteract: Bool
        let isInteractive: Bool
        let openFullScreen: () -> Void
        let beginInteraction: () -> Void
        let endInteraction: () -> Void

        @ViewBuilder
        func body(content: Content) -> some View {
            // One path for a page that may be interactive: only the
            // accessibility values change with the mode, so toggling it
            // never gives the page a new identity and a new web view.
            if offersInteract {
                content
                    .accessibilityElement(children: isInteractive ? .contain : .ignore)
                    .accessibilityLabel(Text(verbatim: name))
                    .accessibilityAddTraits(isInteractive ? AccessibilityTraits() : .isButton)
                    .accessibilityHint(isInteractive ? Text(verbatim: "") : Text("Open full screen"))
                    .accessibilityAction(
                        named: Text(isInteractive ? LocalizedStringKey("Done") : LocalizedStringKey("Interact"))
                    ) {
                        if isInteractive { endInteraction() } else { beginInteraction() }
                    }
                    .accessibilityAction { openFullScreen() }
            } else {
                content
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: name))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint(Text("Open full screen"))
                    .accessibilityAction { openFullScreen() }
            }
        }
    }

    /// The foot of a page cut at the message's height fades out; a page
    /// that fits keeps a fully opaque mask. One view either way, so the
    /// page's web view is never rebuilt when it turns out to be cut.
    private struct CutFootFade: ViewModifier {
        let isCut: Bool

        func body(content: Content) -> some View {
            content.mask {
                LinearGradient(
                    stops: isCut
                        ? [.init(color: .black, location: 0.82), .init(color: .black.opacity(0.15), location: 1)]
                        : [.init(color: .black, location: 0), .init(color: .black, location: 1)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
    }

    private struct LoadKey: Hashable {
        let path: String
        let draws: Bool
        let retries: Int
    }
}

extension HTMLPreviewBlock where Fallback == ReplyPageSource {
    /// HTML the reply wrote (ReplyHTML), drawn as a `::preview` page is;
    /// its source when it can't be drawn.
    init(html: String, isComplete: Bool) {
        self.init(path: "", gatewayMediaDataURL: nil, isComplete: isComplete, written: html) {
            ReplyPageSource(html: html)
        }
    }
}

/// A written page that can't be drawn, as the HTML it is.
struct ReplyPageSource: View {
    let html: String

    var body: some View {
        Text(verbatim: html)
            .scaledFont(.caption.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .textSelection(.enabled)
    }
}

/// The app's colors handed to the page under the names Hermes tells agents
/// to use (`var(--foreground)` and friends), so a widget reads as part of
/// the chat.
struct HTMLPreviewTheme: Equatable {
    let light: Bool
    let foreground: String
    let mutedForeground: String
    let accent: String
    let border: String
    let card: String

    init(light: Bool) {
        let traits = UITraitCollection(userInterfaceStyle: light ? .light : .dark)
        func css(_ color: UIColor) -> String { HTMLPreviewTheme.css(color.resolvedColor(with: traits)) }
        self.light = light
        foreground = css(.label)
        mutedForeground = css(.secondaryLabel)
        accent = css(UIColor(Color.conduitAccent))
        border = css(.separator)
        card = css(.secondarySystemBackground)
    }

    static func css(_ color: UIColor) -> String {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return "currentColor" }
        func channel(_ value: CGFloat) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        let opacity = String(format: "%.3f", Double(min(max(alpha, 0), 1)))
        return "rgba(\(channel(red)),\(channel(green)),\(channel(blue)),\(opacity))"
    }
}

/// The page around an agent's HTML: the theme first (so the file's own
/// styles win), then the scripts that report its height and stand in for
/// Desktop's `window.hermes`.
/// The preview pages read lately, so a row scrolled away and back shows
/// its page without reading and decoding the file again, and two rows
/// naming one file share one read (issue 1961). Keyed by the file on the
/// connected Hermes, as the kept heights are.
@MainActor
final class HTMLPreviewDocuments {
    static let shared = HTMLPreviewDocuments()

    /// A kept page this young is shown without asking the host again.
    static let freshFor: TimeInterval = 30
    /// The pages kept, at most, and their size together (a page is at most
    /// `HTMLPreviewPage.maximumDocumentBytes`).
    static let capacity = 8
    static let byteBudget = 16 * 1024 * 1024

    struct Kept: Equatable {
        let html: String
        let readAt: Date
    }

    private var pages: [String: Kept] = [:]
    /// Least recently read first.
    private var order: [String] = []
    enum Failure: Error, Equatable {
        case gone, tooLarge, unreachable
        case failed(String)
    }
    typealias Answer = Result<String, Failure>
    private var inFlight: [String: (id: UUID, task: Task<Answer, Never>)] = [:]
    /// Files that couldn't be read just now: not asked again until they're
    /// `freshFor` old. A file Hermes can't give drops its kept page too;
    /// one it couldn't be asked for keeps it (issue 2015).
    private var failedAt: [String: (date: Date, reason: Failure)] = [:]
    private let now: () -> Date

    init(now: @escaping () -> Date = { Date() }) {
        self.now = now
    }

    /// The kept page, which counts as just used: the page dropped at
    /// capacity is the one shown longest ago, not read longest ago.
    func kept(_ key: String) -> Kept? {
        guard let page = pages[key] else { return nil }
        if order.last != key {
            order.removeAll { $0 == key }
            order.append(key)
        }
        return page
    }

    func isFresh(_ kept: Kept) -> Bool {
        now().timeIntervalSince(kept.readAt) < Self.freshFor
    }

    /// The file's page from `fetch`'s data URL, decoded off the main
    /// thread. A read already running for `key` is joined, not repeated,
    /// and a page read within `freshFor` is answered as kept.
    /// Nil when there's no page: the file's kept page is still there when
    /// Hermes only couldn't be asked.
    func read(_ key: String, fetch: @escaping () async -> GatewayMediaRead) async -> String? {
        let answer = await read(key, page: {
            let answer = await fetch()
            if case .gone = answer { return .failure(.gone) }
            guard case .dataURL(let dataURL) = answer else { return .failure(.unreachable) }
            let html = await Task.detached(priority: .userInitiated) {
                HTMLPreviewPage.decodedDocument(fromDataURL: dataURL)
            }.value
            guard let html else { return .failure(.gone) }
            return .success(html)
        })
        return try? answer.get()
    }

    func markGone(_ key: String) {
        drop(key)
        failedAt[key] = (now(), .gone)
    }

    /// Explicit retry bypasses negative caching, but still joins a read in flight.
    func retry(_ key: String) {
        failedAt[key] = nil
    }

    func read(_ key: String, page fetch: @escaping () async -> Answer) async -> Answer {
        if let running = inFlight[key] { return await running.task.value }
        if let page = pages[key], isFresh(page) { return .success(page.html) }
        if let failed = failedAt[key], now().timeIntervalSince(failed.date) < Self.freshFor {
            return .failure(failed.reason)
        }
        let id = UUID()
        let task = Task { await fetch() }
        inFlight[key] = (id, task)
        let answer = await task.value
        if inFlight[key]?.id == id {
            inFlight[key] = nil
            switch answer {
            case .success(let html):
                keep(html, for: key)
            case .failure(let reason):
                // A kept page of a file that no longer reads is dropped, so
                // no row shows it again (issue 2003); one Hermes couldn't
                // be asked for stays (issue 2015).
                if reason == .gone { drop(key) }
                failedAt[key] = (now(), reason)
            }
        }
        return answer
    }

    /// Every page and read: they go with the saved chats, since the next
    /// sign-in may be another account. Given a dashboard, only its pages
    /// go, with any page not tied to a dashboard.
    func removeAll(dashboardID: UUID? = nil) {
        guard let dashboardID else {
            pages.removeAll()
            order.removeAll()
            inFlight.removeAll()
            failedAt.removeAll()
            return
        }
        // A file's page and a Live Page are each tied to their dashboard;
        // anything else goes with any of them.
        let tied = ["preview|path|", "livepage|path|"]
        let its = tied.map { $0 + dashboardID.uuidString + "|" }
        let goes: (String) -> Bool = { key in
            its.contains { key.hasPrefix($0) } || !tied.contains { key.hasPrefix($0) }
        }
        pages = pages.filter { !goes($0.key) }
        order.removeAll(where: goes)
        inFlight = inFlight.filter { !goes($0.key) }
        failedAt = failedAt.filter { !goes($0.key) }
    }

    private func drop(_ key: String) {
        pages[key] = nil
        order.removeAll { $0 == key }
    }

    func keep(_ html: String, for key: String) {
        failedAt[key] = nil
        pages[key] = Kept(html: html, readAt: now())
        order.removeAll { $0 == key }
        order.append(key)
        var bytes = pages.values.reduce(0) { $0 + $1.html.utf8.count }
        while order.count > 1, order.count > Self.capacity || bytes > Self.byteBudget {
            let dropped = order.removeFirst()
            bytes -= pages.removeValue(forKey: dropped)?.html.utf8.count ?? 0
        }
    }
}

enum HTMLPreviewPage {
    enum Presentation {
        case inline
        case fullScreen
    }

    static let messageHandlerName = "conduitPreview"
    /// No base URL: the page has no origin of its own, so it can't reach
    /// files on the phone or pass for a site.
    static let baseURL: URL? = nil
    /// The page can draw anything and load images, media, styles and
    /// scripts from anywhere, but can't send data off with fetch, XHR,
    /// sockets, beacons or forms, or load frames, workers or plug-ins that
    /// would run outside this policy (#770). A policy in the file itself
    /// only adds limits; it can't lift these. What it may still load can
    /// carry data one way in the URL; blocking that would break charts
    /// drawn with a CDN library.
    /// WebRTC is outside any policy; closing it would take a script of the
    /// app's own in the page.
    static let contentSecurityPolicy = "connect-src data: blob:; frame-src 'none'; worker-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'"

    /// The app listens for the inline page's height and nothing else.
    static func messageHandlerNames(reportsHeight: Bool) -> [String] {
        reportsHeight ? [messageHandlerName] : []
    }
    static let placeholderHeight: CGFloat = 280
    /// The height an inline page lays out in (its `100vh`) until it
    /// measures taller: a page sized by the screen draws at a phone's
    /// height, as full screen draws it, rather than the card's room.
    static let inlineViewportHeight: CGFloat = 640
    static let minimumInlineHeight: CGFloat = 60
    /// The tallest a page draws in a message; full screen shows the rest.
    static let maximumInlineHeight: CGFloat = 900
    /// Larger files get the file card rather than a page.
    static let maximumDocumentBytes = 4 * 1024 * 1024

    static func clampedInlineHeight(_ height: CGFloat) -> CGFloat {
        min(maximumInlineHeight, max(minimumInlineHeight, height.rounded(.up)))
    }

    static func inlineLayoutHeight(room: CGFloat) -> CGFloat {
        max(inlineViewportHeight, room)
    }

    /// A page taller than a message shows, whose foot fades in the message.
    static func isCutInline(_ height: CGFloat) -> Bool {
        height.rounded(.up) > maximumInlineHeight
    }

    /// The file's text from the dashboard's data URL, or nil when it isn't
    /// a readable text file of a sensible size.
    static func decodedDocument(fromDataURL dataURL: String) -> String? {
        // Too large is told from the encoded length, before decoding.
        guard let comma = dataURL.firstIndex(of: ","),
              dataURL[dataURL.index(after: comma)...].utf8.count <= ((maximumDocumentBytes + 2) / 3) * 4,
              let data = DataURLLimits.decodeBase64DataURL(dataURL),
              data.count <= maximumDocumentBytes else { return nil }
        // UTF-8 only: any bytes decode as Latin-1, so invalid or non-UTF-8
        // bytes would draw as garbage instead of falling back to the card.
        guard let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// `storage`: a Live Page opened by its id, handed `window.hermes`
    /// with its storage before its own scripts run (PageStorageBridge).
    static func framed(_ document: String, theme: HTMLPreviewTheme, presentation: Presentation,
                       storage: Bool = false, headAddition: String = "") -> String {
        let prelude = themePrelude(theme, presentation: presentation) + (storage ? PageStorageBridge.script : "") + headAddition
        let withPrelude: String
        let tags = HTMLTagScan(document)
        if let headEnd = tags.head ?? tags.html {
            withPrelude = String(document[..<headEnd]) + prelude + String(document[headEnd...])
        } else if let doctypeEnd = doctypeEnd(in: document) {
            withPrelude = String(document[..<doctypeEnd]) + prelude + String(document[doctypeEnd...])
        } else {
            withPrelude = prelude + document
        }
        let scripts = bridgeScript(reportsHeight: presentation == .inline, definesHermes: !storage)
        let page: String
        let framedTags = HTMLTagScan(withPrelude)
        // Before the body's end, else before a `<plaintext>`, whose text runs to the end.
        if let at = framedTags.bodyClose ?? framedTags.plaintext {
            page = String(withPrelude[..<at]) + scripts + String(withPrelude[at...])
        } else {
            page = withPrelude + scripts
        }
        return withPolicyFirst(page)
    }

    /// The policy goes before anything of the file's but a leading doctype
    /// (moving that would change how the page lays out), so no script of
    /// the file's runs before it. The `<head>` the theme looks for can sit
    /// after a script, or inside one. A doctype after a comment or a byte
    /// order mark still leads: putting the policy before it would turn a
    /// standards-mode page into a quirks-mode one (Yelan audit 4903).
    private static func withPolicyFirst(_ page: String) -> String {
        let policy = #"<meta http-equiv="Content-Security-Policy" content="\#(contentSecurityPolicy)">"#
        guard let doctypeEnd = doctypeEnd(in: page) else { return policy + page }
        return String(page[..<doctypeEnd]) + policy + String(page[doctypeEnd...])
    }

    /// The page fits the phone's width, follows the app's light or dark
    /// look, and sits on the message with no margin or background of its
    /// own unless the file sets them. GenUI boards read Hermes Desktop's
    /// names for the same colors (`--ui-accent` and the rest,
    /// hermes-genui#105), so those point at ours too.
    private static func themePrelude(_ theme: HTMLPreviewTheme, presentation: Presentation) -> String {
        let scheme = theme.light ? "light" : "dark"
        let background = presentation == .inline ? "transparent" : (theme.light ? "#ffffff" : "#000000")
        return """
        <meta name="viewport" content="width=device-width,initial-scale=1"><style>:root{color-scheme:\(scheme);--foreground:\(theme.foreground);--muted-foreground:\(theme.mutedForeground);--accent:\(theme.accent);--border:\(theme.border);--card:\(theme.card);--ui-text-tertiary:var(--muted-foreground);--ui-accent:var(--accent);--ui-stroke-tertiary:var(--border);--ui-bg-card:var(--card)}html,body{margin:0;padding:0;background:\(background);color:var(--foreground);font-family:-apple-system,BlinkMacSystemFont,sans-serif;-webkit-text-size-adjust:100%}</style>
        """
    }

    /// `window.hermes.send` exists so a Desktop widget's buttons don't throw;
    /// Conduit doesn't send widget prompts, so it answers that the prompt
    /// wasn't delivered, as Desktop does when no composer takes it.
    /// A page with storage was handed its `window.hermes` already, which
    /// this leaves as it is.
    private static func bridgeScript(reportsHeight: Bool, definesHermes: Bool = true) -> String {
        let hermes = definesHermes ? "window.hermes={maxLength:500,send:function(){return Promise.resolve({ok:false,error:'undelivered'})}};" : ""
        guard reportsHeight else { return "<script>(function(){\(hermes)})()</script>" }
        return """
        <script>(function(){\(hermes)var last=0;function measure(){var b=document.body;if(!b)return 0;var bottom=0;for(var i=0;i<b.children.length;i++){var r=b.children[i].getBoundingClientRect();if(r.width===0&&r.height===0)continue;var s=getComputedStyle(b.children[i]);bottom=Math.max(bottom,r.bottom+window.scrollY+(parseFloat(s.marginBottom)||0));}return Math.ceil(bottom||b.scrollHeight);}function post(){var h=measure();if(h>0&&Math.abs(h-last)>1){last=h;try{window.webkit.messageHandlers.\(messageHandlerName).postMessage({height:h})}catch(e){}}}if(typeof ResizeObserver==='function'){var o=new ResizeObserver(post);o.observe(document.documentElement);if(document.body)o.observe(document.body);}addEventListener('load',post);setTimeout(post,250);setTimeout(post,1500);post();})()</script>
        """
    }

    private static func doctypeEnd(in document: String) -> String.Index? {
        HTMLTagScan.leadingDoctypeEnd(in: document)
    }

    /// The page itself stays; frames (which the policy blocks too) and
    /// navigations away from it are cancelled, and a link the user tapped
    /// opens in the browser. A navigation without a URL is the page's own
    /// load.
    static func navigationDecision(url: URL?, isMainFrame: Bool, userTapped: Bool) -> (allow: Bool, openExternally: URL?) {
        let scheme = url?.scheme?.lowercased()
        if url == nil || url?.absoluteString == "about:blank" {
            return (true, nil)
        }
        if isMainFrame, userTapped, let url, scheme == "https" || scheme == "http" {
            return (false, url)
        }
        return (false, nil)
    }
}

/// The page an agent's HTML draws in. Nothing it stores outlives it, and
/// its only message to the app is its height.
struct HTMLPreviewWebView: UIViewRepresentable {
    let html: String
    let interactive: Bool
    var onHeight: ((CGFloat) -> Void)? = nil
    var onFailed: (() -> Void)? = nil
    /// Called before an actual document reload, so a page made interactive
    /// in place can return to static; full-screen pages pass nil.
    var onWillReload: (() -> Void)? = nil
    /// A Live Page's storage (`window.hermes.storage`); nil for any other
    /// page, which has none.
    var storage: PageStorage? = nil
    /// Opens a file for that Live Page's `window.hermes.openFile`, asked only
    /// for a tap in it: nil once it's open, else why not.
    var openFile: PageStorageHandler.OpenFile? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = Self.configuration(
            reportsHeight: onHeight != nil,
            handler: MarkupMessageProxy(context.coordinator),
            storage: storage,
            tap: context.coordinator.tap,
            openFile: { [weak coordinator = context.coordinator] path in
                guard let coordinator else { return PageFiles.Refusal.unavailable.rawValue }
                return await coordinator.openFile(path)
            }
        )
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        Self.apply(interactive: interactive, to: view)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        context.coordinator.onHeight = onHeight
        context.coordinator.onFailed = onFailed
        context.coordinator.onWillReload = onWillReload
        context.coordinator.opensFile = openFile
        context.coordinator.load(html, into: view)
        return view
    }

    /// What keeps an agent's script harmless: nothing stored outlives the
    /// page, no window opens on its own, and the only message the app takes
    /// is the height, and a Live Page's storage calls and the files a tap in
    /// it opens. Tests hold this in place.
    static func configuration(reportsHeight: Bool, handler: WKScriptMessageHandler,
                              storage: PageStorage? = nil, tap: PageTap? = nil,
                              openFile: PageStorageHandler.OpenFile? = nil) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        for name in HTMLPreviewPage.messageHandlerNames(reportsHeight: reportsHeight) {
            configuration.userContentController.add(handler, name: name)
        }
        if let storage {
            configuration.userContentController.addScriptMessageHandler(
                PageStorageHandler(storage, openFile: openFile ?? { _ in PageFiles.Refusal.unavailable.rawValue }),
                contentWorld: .page, name: PageStorageBridge.messageHandlerName
            )
            if let tap {
                configuration.userContentController.add(tap, contentWorld: PageTap.world, name: PageTap.messageHandlerName)
                configuration.userContentController.addUserScript(
                    WKUserScript(source: PageTap.source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: PageTap.world))
            }
        }
        return configuration
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        // A page made interactive in place takes touches from then on; one
        // left static gives them back to the chat's scroll view.
        Self.apply(interactive: interactive, to: view)
        context.coordinator.onHeight = onHeight
        context.coordinator.onFailed = onFailed
        context.coordinator.onWillReload = onWillReload
        context.coordinator.opensFile = openFile
        context.coordinator.load(html, into: view)
    }

    /// The page and its own scrolling follow the same switch: inactive,
    /// the chat scrolls over it; interactive, its controls and content do.
    static func apply(interactive: Bool, to view: WKWebView) {
        if view.isUserInteractionEnabled != interactive {
            view.isUserInteractionEnabled = interactive
            if !interactive { view.endEditing(true) }
        }
        if view.scrollView.isScrollEnabled != interactive {
            view.scrollView.isScrollEnabled = interactive
        }
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        // A no-op for the full-screen page, which never added it.
        view.configuration.userContentController.removeScriptMessageHandler(forName: HTMLPreviewPage.messageHandlerName)
        view.configuration.userContentController.removeScriptMessageHandler(
            forName: PageStorageBridge.messageHandlerName, contentWorld: .page
        )
        view.configuration.userContentController.removeScriptMessageHandler(
            forName: PageTap.messageHandlerName, contentWorld: PageTap.world
        )
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.stopLoading()
        coordinator.onHeight = nil
        coordinator.onFailed = nil
        coordinator.onWillReload = nil
        coordinator.opensFile = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        var onHeight: ((CGFloat) -> Void)?
        var onFailed: (() -> Void)?
        var onWillReload: (() -> Void)?
        var opensFile: PageStorageHandler.OpenFile?
        let tap = PageTap()
        private var html = ""
        private var reloads = MarkupReloads()

        /// The page asked for a file: refused unless the user has just tapped in it.
        func openFile(_ path: String?) async -> String? {
            guard let opensFile else { return PageFiles.Refusal.unavailable.rawValue }
            guard tap.take() else { return PageFiles.Refusal.notAllowed.rawValue }
            let refusal = await opensFile(path)
            // Tapped while that one was on its way: not another file's tap.
            tap.forget()
            return refusal
        }

        /// Loads once per page; SwiftUI calls this on every update.
        func load(_ html: String, into view: WKWebView) {
            guard html != self.html else { return }
            notifyWillReload()
            self.html = html
            reloads = MarkupReloads()
            tap.forget()
            view.loadHTMLString(html, baseURL: HTMLPreviewPage.baseURL)
        }

        /// The page's owner changes before the reload, not inside the
        /// SwiftUI update that asked for it.
        private func notifyWillReload() {
            guard let onWillReload else { return }
            DispatchQueue.main.async { onWillReload() }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let height = body["height"] as? Double,
                  height.isFinite, height > 0 else { return }
            reloads.pageDrew()
            onHeight?(CGFloat(height))
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard !html.isEmpty else { return }
            if reloads.mayReload() {
                notifyWillReload()
                tap.forget()
                webView.loadHTMLString(html, baseURL: HTMLPreviewPage.baseURL)
            } else {
                onFailed?()
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            let decision = HTMLPreviewPage.navigationDecision(
                url: navigationAction.request.url,
                isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true,
                userTapped: navigationAction.navigationType == .linkActivated
            )
            if let url = decision.openExternally { UIApplication.shared.open(url) }
            decisionHandler(decision.allow ? .allow : .cancel)
        }

        /// `target="_blank"` links: no new page, the browser instead.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            let decision = HTMLPreviewPage.navigationDecision(
                url: navigationAction.request.url,
                isMainFrame: true,
                userTapped: navigationAction.navigationType == .linkActivated
            )
            if let url = decision.openExternally { UIApplication.shared.open(url) }
            return nil
        }
    }
}

/// An agent's page full screen, where it can be touched, scrolled and
/// zoomed.
struct HTMLPreviewSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let name: String
    let html: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            HTMLPreviewWebView(
                html: HTMLPreviewPage.framed(html, theme: HTMLPreviewTheme(light: colorScheme == .light), presentation: .fullScreen),
                interactive: true,
                // WebKit kept ending the page: close rather than stay blank.
                onFailed: { dismiss() }
            )
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(Text(verbatim: name))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
        // A wide page can fill the phone turned sideways (issue 5184).
        .turnsWithPhone()
    }
}