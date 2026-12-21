//
//  V2PlacesPage.swift
//  Conduit
//
//  Places, a tab that is always in the bar (Eric, 2026-12-15): every page
//  that isn't a chat, in one fixed order (Studio, Pulse, Artifacts, Inbox,
//  Live Pages), each with a look at what's in it. A place the host doesn't
//  have is left out; one with nothing in it is a single compact row; one
//  with something shows it (Studio's film as a poster, Pulse's newest
//  cards, Artifacts' pictures before its files). The order never changes:
//  a badge says what's new. Tapping a heading opens the place; tapping
//  what it shows opens that thing. Studio, Pulse, Artifacts, Inbox and
//  Live Pages can each still be a tab of their own (Settings > Appearance >
//  Tabs).
//

import ImageIO
import SwiftUI
import UIKit

/// Places, mounted the way Artifacts is: its page follows the gate's held
/// updates. `root`: the tab's root (or the split list's).
struct V2PlacesPageGate: View, Equatable {
    @IdentityEquatable var appState: AppState
    var root = true

    var body: some View {
        V2HeldPage(appState: appState, root: root) { V2PlacesPage() }
    }
}

/// What Places shows of each place, worked out from what the host answered.
enum PlacesPreview {
    /// The pictures and files Artifacts shows: how many fit one row.
    static let artifactCount = 4

    /// The films, the one changed last first: Studio's poster is its.
    static func films(_ films: [StudioFilmSummary]) -> [StudioFilmSummary] {
        films.sorted { ($0.updated ?? .distantPast, $1.id) > ($1.updated ?? .distantPast, $0.id) }
    }

    /// The picture a film is shown by: its first shot's poster, else a still
    /// on its Shelf the host keeps a preview of, else none.
    static func poster(_ film: StudioFilm) -> String? {
        if let poster = film.previews.filter({ $0.hasPrefix("posters/") }).sorted().first { return poster }
        return film.shelf.first { $0.kind == "image" && !$0.declined && film.previews.contains($0.file) }?.file
    }

    /// What waits on the person in a film: what its agents asked them to
    /// make, and what they put on the Shelf that's neither kept nor turned down.
    static func waiting(_ film: StudioFilm) -> Int {
        film.needs.count + film.shelf.filter { !$0.approved && !$0.declined && !$0.mine }.count
    }

    /// Pulse's cards still open (the cards of their own and a brief's open
    /// ones), the two newest.
    static func pulseCards(_ cards: [PulseCard]) -> [PulseCard] {
        let layout = PulseLayout(cards: cards)
        let briefs = layout.briefs.flatMap { $0.items.filter { !$0.isCleared } }
        let open = (layout.open.filter { !$0.isHeld } + briefs)
            .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
        return Array(open.prefix(2))
    }

    /// Pictures first, newest first, then files to fill the row: a list of
    /// text files says less than one picture does (Eric, 2026-12-15).
    static func artifacts(images: [ArtifactItem], all: [ArtifactItem]) -> [ArtifactItem] {
        let newest: ([ArtifactItem]) -> [ArtifactItem] = { $0.sorted { $0.date > $1.date } }
        var seen: Set<String> = []
        var shown: [ArtifactItem] = []
        for item in newest(images) + newest(all.filter { !$0.isVisual })
        where item.canOpen && shown.count < artifactCount && seen.insert(item.id).inserted {
            shown.append(item)
        }
        return shown
    }

    /// Whether an artifact shows as a picture rather than a file's card.
    static func showsPicture(_ item: ArtifactItem) -> Bool {
        item.isVisual && (item.path != nil || item.kind == .image)
    }
}

/// What Places read from the host: each place's look, nil until it answered.
@MainActor
final class PlacesModel: ObservableObject {
    struct Film: Identifiable, Equatable {
        let summary: StudioFilmSummary
        var waiting = 0
        /// The first need's words, which say what the film waits on.
        var ask: String?
        var id: String { summary.id }
    }

    @Published private(set) var films: [Film]?
    @Published private(set) var posters: [String: UIImage] = [:]
    /// What each poster was read from (the film's update and the picture's
    /// key): a film changed since, or a new poster, reads it again.
    private var posterTags: [String: String] = [:]
    @Published private(set) var pulseCards: [PulseCard]?
    @Published private(set) var artifacts: [ArtifactItem]?
    private var generation = 0
    /// The films shown with a poster: the newest, and the three beside it.
    static let filmsShown = 4

    func reset() {
        generation += 1
        films = nil
        posters = [:]
        posterTags = [:]
        pulseCards = nil
        artifacts = nil
    }

    func reload(_ appState: AppState) async {
        generation += 1
        let reading = generation
        // One request for Pulse first; Studio's posters and the stores'
        // artifacts take a few.
        if appState.showsPulseScreen { await readPulse(appState, reading) } else { pulseCards = nil }
        guard reading == generation else { return }
        if appState.supportsStudioFilms { await readStudio(appState.studioFilmsClient, reading) } else { films = nil }
        guard reading == generation else { return }
        if appState.supportsArtifacts { await readArtifacts(appState, reading) } else { artifacts = nil }
    }

    private func readPulse(_ appState: AppState, _ reading: Int) async {
        guard let page = try? await appState.pulseClient.feed(proposals: appState.pulseSuggests) else { return }
        guard reading == generation else { return }
        pulseCards = PlacesPreview.pulseCards(page.cards)
    }

    private func readArtifacts(_ appState: AppState, _ reading: Int) async {
        let sources = appState.artifactSources(for: .profile)
        var images: [ArtifactItem] = []
        var answered = false
        for source in sources {
            guard let page = try? await appState.artifactsClient(for: source)
                .page(source, filter: .images, showMissing: false) else { continue }
            guard reading == generation else { return }
            answered = true
            images += ArtifactFeed.tagged(page.items, from: source)
        }
        guard answered else { return }
        var all: [ArtifactItem] = []
        // Too few pictures to fill the row: the newest files fill it.
        if PlacesPreview.artifacts(images: images, all: []).count < PlacesPreview.artifactCount {
            for source in sources {
                guard let page = try? await appState.artifactsClient(for: source)
                    .page(source, filter: .all, showMissing: false) else { continue }
                guard reading == generation else { return }
                all += ArtifactFeed.tagged(page.items, from: source)
            }
        }
        // a read a reset outdated (its last request failing past the checks above) publishes nothing
        guard reading == generation else { return }
        artifacts = PlacesPreview.artifacts(images: images, all: all)
    }

    private func readStudio(_ client: StudioFilmsClient, _ reading: Int) async {
        guard let list = try? await client.list() else { return }
        guard reading == generation else { return }
        let sorted = PlacesPreview.films(list)
        // The list shows at once; each film's poster and asks follow.
        films = sorted.map { Film(summary: $0) }
        for (index, summary) in sorted.prefix(Self.filmsShown).enumerated() {
            guard let film = try? await client.film(summary.id) else { continue }
            guard reading == generation else { return }
            films?[index].waiting = PlacesPreview.waiting(film)
            films?[index].ask = film.needs.first.map { "\(film.agentName($0.by)): \($0.prompt)" }
            guard let key = PlacesPreview.poster(film) else {
                // its poster is gone: the film shows without one
                posters[summary.id] = nil
                posterTags[summary.id] = nil
                continue
            }
            let tag = "\(summary.updated?.timeIntervalSince1970 ?? 0)|\(key)"
            guard posters[summary.id] == nil || posterTags[summary.id] != tag,
                  let file = try? await client.preview(summary.id, file: key) else { continue }
            // Studio clears its previews' folder when it opens: the picture is
            // read at once and its file let go.
            let image = await Task.detached(priority: .utility) { Self.downsampled(file) }.value
            try? FileManager.default.removeItem(at: file)
            guard reading == generation else { return }
            if let image {
                posters[summary.id] = image
                posterTags[summary.id] = tag
            }
        }
    }

    nonisolated private static func downsampled(_ file: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 900,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map(UIImage.init(cgImage:))
    }
}

/// The tab's root.
struct V2PlacesPage: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @StateObject private var model = PlacesModel()
    @StateObject private var pages = PagesListModel()
    @State private var studio: StudioOpening?
    @State private var openPage: PageRow?
    @Environment(\.v2Shell) private var shell
    /// Shown once already: the next appearance is a page pushed over it
    /// popping, and what was cleared or made there shows.
    @State private var appeared = false

    /// Studio over Places, at a film or at its list.
    private struct StudioOpening: Identifiable {
        let id = UUID()
        let film: StudioFilmSummary?
    }

    /// The places, in their one order.
    enum Place: Hashable {
        case studio, pulse, artifacts, inbox, pages
    }

    /// What the page is read for: a dashboard or profile switch, or a
    /// plugin saying it has a place, reads it again.
    private struct Reading: Equatable {
        let dashboard: UUID?
        let profile: String
        let connected: Bool
        let studio: Bool
        let pulse: Bool
        let artifacts: Bool
        let pages: [PageSource]
    }

    private var reading: Reading {
        Reading(dashboard: appState.activeDashboardID, profile: appState.activeProfile, connected: appState.isConnected,
                studio: appState.supportsStudioFilms, pulse: appState.showsPulseScreen,
                artifacts: appState.supportsArtifacts, pages: appState.offersPages ? appState.pageSources : [])
    }

    /// A place this account was refused (issue 5183): greyed with a lock.
    /// It still opens, to say why.
    private func isRestricted(_ place: Place) -> Bool {
        switch place {
        case .studio: appState.isRestricted(.studio)
        case .pulse: appState.isRestricted(.pulse)
        default: false
        }
    }

    /// The places this host has.
    private var places: [Place] {
        var places: [Place] = []
        if appState.supportsStudioFilms { places.append(.studio) }
        if appState.showsPulseScreen { places.append(.pulse) }
        places.append(.artifacts)
        if appState.showsInboxScreen { places.append(.inbox) }
        if appState.offersPages { places.append(.pages) }
        return places
    }

    private var inboxItems: [HermesInboxItem] { Array(appState.inboxItems.prefix(2)) }
    private var pageRows: [PageRow] { Array(PagesListModel.newestFirst(pages.rows).prefix(3)) }

    /// Whether a place has something to show, else it's a compact row.
    private func isFull(_ place: Place) -> Bool {
        switch place {
        case .studio: return model.films?.isEmpty == false
        case .pulse: return model.pulseCards?.isEmpty == false
        case .artifacts: return model.artifacts?.isEmpty == false
        case .inbox: return !inboxItems.isEmpty
        case .pages: return !pageRows.isEmpty
        }
    }

    /// The places in order, side-by-side compact rows sharing one card.
    private var runs: [[Place]] {
        var runs: [[Place]] = []
        for place in places {
            if !isFull(place), let last = runs.last?.last, !isFull(last) {
                runs[runs.count - 1].append(place)
            } else {
                runs.append([place])
            }
        }
        return runs
    }

    var body: some View {
        ZStack {
            V2Backdrop(drifts: false)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    ForEach(runs, id: \.self) { run in
                        if run.count == 1, let place = run.first, isFull(place) {
                            full(place)
                        } else {
                            compactCard(run)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
            .refreshable { await read() }
        }
        // Pulse's every-minute read while Places shows, as on Chats and Bots, so its badge lights here
        .background(PulseFeedReader())
        .navigationTitle(Text(AppLocalization.string("Places")))
        .navigationBarTitleDisplayMode(.large)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            V2ListCallBar()
        }
        .task(id: reading) {
            guard reading.connected else { return }
            await read()
        }
        .onChange(of: appState.activeDashboardID) { _, _ in
            // Another host's films and cards never show under this one.
            model.reset()
            pages.reset()
            openPage = nil
        }
        .onChange(of: appState.activeProfile) { _, _ in
            // nor another bot's files and cards under this one, even when its read fails
            model.reset()
        }
        .onAppear {
            defer { appeared = true }
            guard appeared else { return }
            readAgain()
        }
        .onChange(of: shell.isTabActive) { _, active in
            // the shell keeps a tab left: back on it, what changed meanwhile shows
            if active { readAgain() }
        }
        .fullScreenCover(item: $studio, onDismiss: readAgain) { opening in
            V2StudioScreen(appState: appState, opening: opening.film)
        }
        .sheet(item: $openPage) { row in
            PageViewerSheet(summary: row.page, client: appState.pagesClient(for: row.source))
        }
    }

    private func readAgain() {
        guard appState.isConnected else { return }
        Task { await read() }
    }

    private func read() async {
        if appState.offersPages {
            await pages.reloadAvailablePages(in: appState)
        }
        await model.reload(appState)
    }

    // MARK: - Headings

    private func title(_ place: Place) -> String {
        switch place {
        case .studio: return AppLocalization.string("Studio")
        case .pulse: return AppLocalization.string("Pulse")
        case .artifacts: return AppLocalization.string("Artifacts")
        case .inbox: return AppLocalization.string("Inbox")
        case .pages: return AppLocalization.string("Live Pages")
        }
    }

    private func symbol(_ place: Place) -> String {
        switch place {
        case .studio: return "film.stack"
        case .pulse: return "waveform.path.ecg"
        case .artifacts: return "square.grid.2x2"
        case .inbox: return "tray"
        case .pages: return "macwindow"
        }
    }

    /// The count a place's badge shows: what's new or waits on the person.
    private func badge(_ place: Place) -> Int {
        switch place {
        case .studio: return (model.films ?? []).reduce(0) { $0 + $1.waiting }
        case .pulse: return appState.pulseUnseen
        case .inbox: return appState.inboxUnreadTotal
        case .artifacts, .pages: return 0
        }
    }

    /// What a compact row says beside its name.
    private func hint(_ place: Place) -> String? {
        switch place {
        case .studio: return model.films == nil ? nil : AppLocalization.string("No films yet")
        case .pulse: return model.pulseCards == nil ? nil : AppLocalization.string("All caught up")
        case .artifacts: return model.artifacts == nil ? nil : AppLocalization.string("No Artifacts Yet")
        case .inbox: return !appState.inboxLoaded || badge(.inbox) > 0 ? nil : AppLocalization.string("All caught up")
        case .pages: return pages.phase == .loaded ? AppLocalization.string("No Live Pages Yet", table: .chat) : nil
        }
    }

    /// Opens the place itself.
    @ViewBuilder
    private func opener<Label: View>(_ place: Place, @ViewBuilder label: () -> Label) -> some View {
        switch place {
        case .studio:
            Button {
                Haptics.selection()
                studio = StudioOpening(film: nil)
            } label: { label() }
        case .pulse: NavigationLink(value: V2Route.pulse) { label() }
        case .artifacts: NavigationLink(value: V2Route.artifacts) { label() }
        case .inbox: NavigationLink(value: V2Route.inbox) { label() }
        case .pages: NavigationLink(value: V2Route.pages) { label() }
        }
    }

    private func badgeView(_ count: Int) -> some View {
        Text(verbatim: count > 99 ? "99+" : "\(count)")
            .scaledFont(.caption2.weight(.bold))
            .foregroundStyle(Color.black)
            .padding(.horizontal, 6)
            .frame(minWidth: 20, minHeight: 20)
            .background(Color.conduitAccent, in: Capsule())
            .accessibilityHidden(true)
    }

    private func heading(_ place: Place) -> some View {
        opener(place) {
            HStack(spacing: 8) {
                Image(systemName: symbol(place))
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.conduitAccent)
                    .accessibilityHidden(true)
                Text(verbatim: title(place))
                    .scaledFont(.title3.weight(.bold))
                    .foregroundStyle(Color.primary)
                if badge(place) > 0 { badgeView(badge(place)) }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(badge(place) > 0 ? "\(title(place)), \(badge(place))" : title(place))
        .accessibilityAddTraits(.isHeader)
    }

    // MARK: - Compact rows

    private func compactCard(_ run: [Place]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(run.enumerated()), id: \.element) { index, place in
                if index > 0 { Divider().padding(.leading, 48) }
                opener(place) {
                    HStack(spacing: 12) {
                        Image(systemName: symbol(place))
                            .scaledFont(.body.weight(.semibold))
                            .foregroundStyle(Color.conduitAccent)
                            .frame(width: 24)
                            .accessibilityHidden(true)
                        Text(verbatim: title(place))
                            .scaledFont(.body.weight(.semibold))
                            .foregroundStyle(Color.primary)
                        if badge(place) > 0 { badgeView(badge(place)) }
                        Spacer(minLength: 8)
                        if let hint = isRestricted(place) ? RestrictedSurfaceText.title : hint(place) {
                            Text(verbatim: hint)
                                .scaledFont(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Image(systemName: isRestricted(place) ? RestrictedSurfaceText.symbol : "chevron.right")
                            .scaledFont(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .opacity(isRestricted(place) ? 0.45 : 1)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
            }
        }
        .conduitGlassSurface(cornerRadius: 18)
    }

    // MARK: - Full places

    @ViewBuilder
    private func full(_ place: Place) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            heading(place)
            switch place {
            case .studio: studioLook
            case .pulse: pulseLook
            case .artifacts: artifactsLook
            case .inbox: inboxLook
            case .pages: pagesLook
            }
        }
    }

    /// The film changed last as a poster, what it waits on over it, and the
    /// next films small beside its corner.
    @ViewBuilder
    private var studioLook: some View {
        if let films = model.films, let first = films.first {
            Button {
                Haptics.selection()
                studio = StudioOpening(film: first.summary)
            } label: {
                ZStack(alignment: .bottomLeading) {
                    poster(first.id)
                        .frame(height: 170)
                        .frame(maxWidth: .infinity)
                        .clipped()
                    LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
                    HStack(alignment: .bottom, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Text(verbatim: first.summary.title)
                                if first.waiting > 0 {
                                    Text(verbatim: "·")
                                    Text(verbatim: AppLocalization.string("Needs you"))
                                }
                            }
                            .scaledFont(.caption.weight(.semibold))
                            .foregroundStyle(first.waiting > 0 ? Color.conduitAccent : Color.white.opacity(0.85))
                            .lineLimit(1)
                            Text(verbatim: first.ask ?? first.summary.title)
                                .scaledFont(.headline)
                                .foregroundStyle(.white)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel(first.waiting > 0
                ? "\(first.summary.title), \(AppLocalization.string("Needs you"))" : first.summary.title)
            if films.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(films.dropFirst().prefix(PlacesModel.filmsShown - 1)) { film in
                            Button {
                                Haptics.selection()
                                studio = StudioOpening(film: film.summary)
                            } label: {
                                ZStack(alignment: .bottomLeading) {
                                    poster(film.id)
                                        .frame(width: 120, height: 68)
                                        .clipped()
                                    LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .center, endPoint: .bottom)
                                    Text(verbatim: film.summary.title)
                                        .scaledFont(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                        .padding(6)
                                }
                                .frame(width: 120, height: 68)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(PressableButtonStyle())
                            .accessibilityLabel(film.summary.title)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func poster(_ filmID: String) -> some View {
        if let image = model.posters[filmID] {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
        } else {
            LinearGradient(colors: [Color.conduitAccent.opacity(0.35), Color.primary.opacity(0.08)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay {
                    Image(systemName: "film")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
        }
    }

    /// Pulse's two newest open cards, each with its bot's face; a card not
    /// seen yet says New in its byline (no edge bar: Eric, 2026-12-15).
    private var pulseLook: some View {
        HStack(spacing: 8) {
            ForEach(model.pulseCards ?? []) { card in
                Button {
                    Haptics.selection()
                    appState.openPulse(card: card.id)
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            ProfileAvatarView(profile: card.profile.isEmpty ? appState.activeProfile : card.profile,
                                              displayName: botName(card),
                                              url: appState.profileAvatarURL(for: card.profile.isEmpty ? appState.activeProfile : card.profile),
                                              size: 20)
                                .clipShape(BotFaceShape())
                                .accessibilityHidden(true)
                            byline(card)
                                .scaledFont(.caption)
                                .lineLimit(1)
                        }
                        Text(verbatim: card.title.isEmpty ? card.heading : card.title)
                            .scaledFont(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
                    .conduitGlassSurface(cornerRadius: 16)
                    .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityElement(children: .combine)
            }
            if (model.pulseCards ?? []).count == 1 { Color.clear.frame(maxWidth: .infinity) }
        }
    }

    private func botName(_ card: PulseCard) -> String {
        appState.profileDisplayName(card.profile.isEmpty ? appState.activeProfile : card.profile)
    }

    private func byline(_ card: PulseCard) -> Text {
        var parts: [Text] = []
        if card.seenAt == nil {
            parts.append(Text(verbatim: AppLocalization.string("New")).foregroundColor(Color.conduitAccent).bold())
        }
        parts.append(Text(verbatim: botName(card)).foregroundColor(.secondary))
        if let created = card.createdAt {
            parts.append(Text(verbatim: PulseLook.relativeString(for: created, relativeTo: Date())).foregroundColor(.secondary))
        }
        var line = parts[0]
        for part in parts.dropFirst() { line = line + Text(verbatim: " · ").foregroundColor(.secondary) + part }
        return line
    }

    /// Pictures first, then files to fill the row.
    private var artifactsLook: some View {
        HStack(spacing: 8) {
            ForEach(model.artifacts ?? [], id: \.id) { item in
                NavigationLink(value: V2Route.artifacts) {
                    artifactTile(item)
                        .aspectRatio(1, contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(PressableButtonStyle())
                .simultaneousGesture(TapGesture().onEnded {
                    Haptics.selection()
                    // The page pushed opens it, as a tap on its row there would.
                    appState.artifactOpenRequest = ArtifactOpenRequest(item: item)
                })
                .accessibilityLabel(item.name)
            }
            ForEach(0..<max(0, PlacesPreview.artifactCount - (model.artifacts ?? []).count), id: \.self) { _ in
                Color.clear.aspectRatio(1, contentMode: .fit).frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder
    private func artifactTile(_ item: ArtifactItem) -> some View {
        if PlacesPreview.showsPicture(item) {
            ArtifactThumbnail(item: item, resolver: appState.artifactMediaResolver(for: item),
                              dashboard: item.dashboardID ?? appState.activeDashboardID,
                              profile: item.otherProfile ?? appState.activeProfile)
        } else {
            VStack(spacing: 6) {
                Image(systemName: Self.fileSymbol(item.kind))
                    .scaledFont(.title3.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(verbatim: item.name)
                    .scaledFont(.caption2.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .conduitGlassSurface(cornerRadius: 12)
        }
    }

    private static func fileSymbol(_ kind: ArtifactItem.Kind) -> String {
        switch kind {
        case .page: return "macwindow"
        case .audio: return "waveform"
        case .link: return "link"
        case .video: return "play.rectangle"
        case .image: return "photo"
        case .document, .file: return "doc.text"
        }
    }

    /// The two newest scheduled-job runs, an unread one with a dot.
    private var inboxLook: some View {
        VStack(spacing: 0) {
            ForEach(Array(inboxItems.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Divider().padding(.leading, 14) }
                Button {
                    Haptics.selection()
                    appState.openHermesInboxItem(item)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Circle()
                            .fill(item.unread ? Color.conduitAccent : Color.clear)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.displayName)
                                .scaledFont(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                            if let profile = appState.hermesInboxProfileLabel(item) {
                                Text(verbatim: profile)
                                    .scaledFont(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            if !item.trimmedPreview.isEmpty {
                                Text(verbatim: item.trimmedPreview)
                                    .scaledFont(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
            }
        }
        .conduitGlassSurface(cornerRadius: 18)
    }

    /// The pages changed last, each opening full screen.
    private var pagesLook: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(pageRows) { row in
                    Button {
                        Haptics.selection()
                        openPage = row
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Image(systemName: "macwindow")
                                .scaledFont(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.conduitAccent)
                                .accessibilityHidden(true)
                            Text(verbatim: row.page.title)
                                .scaledFont(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if !row.page.description.isEmpty {
                                Text(verbatim: row.page.description)
                                    .scaledFont(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .frame(width: 170, height: 110, alignment: .topLeading)
                        .conduitGlassSurface(cornerRadius: 16)
                        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}
