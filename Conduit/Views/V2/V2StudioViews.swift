//
//  V2StudioViews.swift
//  Conduit
//
//  Conduit Studio on the phone (stage 2 of Studio on iPhone): the films
//  Conduit for desktop keeps a copy of on the host, opened from Places.
//  Lighter than Studio on the film's home, the computer or the Hermes host
//  itself: watch a Cut and leave notes at a moment, look over Your changes
//  and send them, approve or turn down what's on the Shelf. What the person
//  does waits in the film's inbox on the host until Studio runs where the
//  film lives, which does it as its own window would and says how it went.
//

import AVKit
import Combine
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Models

@MainActor
final class StudioFilmsModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    @Published private(set) var films: [StudioFilmSummary] = []
    @Published private(set) var phase: Phase = .loading

    /// List reads started, so only the newest one's answer is shown (as the film page's reads).
    private var reads = 0

    /// Another dashboard's films never show under this one, even when its read fails.
    func forget() {
        reads += 1
        films = []
        phase = .loading
    }

    func reload(_ client: StudioFilmsClient) async {
        // A read started earlier (a second Refresh, a pull while one is out) that answers after a newer one never
        // puts the older list back.
        reads += 1
        let read = reads
        do {
            let films = try await client.list()
            guard read == reads else { return }
            self.films = films
            phase = .loaded
        } catch {
            guard read == reads else { return }
            if films.isEmpty { phase = .failed(StudioWords.failure(error)) }
        }
    }
}

@MainActor
final class StudioFilmModel: ObservableObject {
    let id: String
    @Published private(set) var film: StudioFilm?
    /// Why the film couldn't be read; the next read that works clears it.
    @Published private(set) var failure: String?
    /// Why something the person did didn't go; kept until something they do goes.
    @Published private(set) var actionFailure: String?
    /// Something the person did went into the film's inbox, but the read after it didn't answer: the page says it
    /// went rather than that it failed, until a read works.
    @Published private(set) var sentUnread = false
    /// What went in unread was a withdraw: its line says taken back, not sent (#4646's review).
    @Published private(set) var sentUnreadWasWithdraw = false
    /// What the page, the Plan and the Room say while `sentUnread`: a withdraw is taken back, anything else sent.
    var sentUnreadNote: String {
        sentUnreadWasWithdraw
            ? AppLocalization.string("Taken back. It leaves here once your Hermes answers again.")
            : AppLocalization.string("Sent to the film. It shows here once your Hermes answers again.")
    }
    @Published private(set) var sending = false
    /// A file of the person's own is on its way (the busy flag above covers every act).
    @Published private(set) var uploading = false
    /// Previews downloaded so far, by the film's file they are a copy of.
    @Published private(set) var previews: [String: URL] = [:]
    /// Previews whose download failed, offered again with Try again.
    @Published private(set) var failedPreviews: Set<String> = []
    /// The note being written on the Working Cut, kept here so it survives
    /// a look at Your changes or the Shelf, with the Cut and the moment it
    /// was begun on: a newer Cut arriving meanwhile doesn't move it.
    @Published var note = ""
    @Published var noteAt: Double?
    @Published var noteCut: StudioCut?
    private var downloads: [String: Task<URL?, Never>] = [:]
    /// Who waits for each running download.
    private var waiters: [String: Set<UUID>] = [:]
    /// Film reads started, so only the newest one's answer is shown.
    private var reads = 0
    /// Times the page let its previews go: a download that finishes after that keeps nothing.
    private var visits = 0
    /// Previews the film lists that the host answered it no longer has.
    @Published private(set) var missingPreviews: Set<String> = []

    init(id: String) {
        self.id = id
    }

    func reload(_ client: StudioFilmsClient) async {
        // A read started earlier (the page's poll) that answers after a newer
        // one (the read after an act) never puts the older film back.
        reads += 1
        let read = reads
        do {
            let film = try await client.film(id)
            guard read == reads else { return }
            // the page's poll reads the film every 15 s: an unchanged one changes nothing on screen
            if film != self.film { self.film = film }
            if failure != nil { failure = nil }
            if sentUnread { sentUnread = false; sentUnreadWasWithdraw = false }
        } catch {
            guard read == reads else { return }
            failure = StudioWords.failure(error)
        }
    }

    /// Sends what the person did into the film's inbox, then reads the film again; false when the host refused it.
    func send(_ act: [String: Any], _ client: StudioFilmsClient) async -> Bool {
        guard !sending else { return false }
        guard StudioFilmsClient.fits(act) else {
            actionFailure = AppLocalization.string("That’s too long to send to the film.")
            return false
        }
        sending = true
        defer { sending = false }
        do {
            try await client.act(id, act, seen: film?.updatedStamp)
        } catch {
            actionFailure = StudioWords.failure(error)
            return false
        }
        actionFailure = nil
        Haptics.selection()
        // gone in, not yet read back: the newest read that works says no more of it, whichever read that is
        sentUnread = true
        sentUnreadWasWithdraw = false
        await reload(client)
        return true
    }

    /// Sends a file of the person's own (for `need` when it fills one) to the
    /// film, then removes the phone's copy; false when it didn't go. The
    /// film is busy from before the file is read, so a pick made meanwhile
    /// can't slip in and be dropped: the pickers are off until it's done.
    func add(need: String?, _ client: StudioFilmsClient,
             from pick: @escaping () async throws -> StudioPick.File?) async -> Bool {
        guard !sending else { return false }
        sending = true
        uploading = true
        defer {
            sending = false
            uploading = false
        }
        let file: StudioPick.File
        do {
            guard let read = try await pick() else {
                couldNotRead()
                return false
            }
            file = read
        } catch StudioPick.Refusal.tooLarge {
            actionFailure = AppLocalization.string("That file is too large to send to the film (1 GB at most).")
            return false
        } catch {
            couldNotRead()
            return false
        }
        defer { try? FileManager.default.removeItem(at: file.url) }
        let size = (try? file.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= StudioFilmsClient.maxUploadBytes else {
            actionFailure = AppLocalization.string("That file is too large to send to the film (1 GB at most).")
            return false
        }
        do {
            try await client.add(id, file: file.url, name: file.name, need: need)
        } catch {
            actionFailure = StudioWords.failure(error)
            return false
        }
        actionFailure = nil
        Haptics.selection()
        // gone in, not yet read back: the newest read that works says no more of it, whichever read that is
        sentUnread = true
        sentUnreadWasWithdraw = false
        await reload(client)
        return true
    }

    /// A picked file the phone couldn't read, said where action failures are.
    func couldNotRead() {
        actionFailure = AppLocalization.string("That file couldn’t be read.")
    }

    func withdraw(_ entry: StudioInboxEntry, _ client: StudioFilmsClient) async {
        // one act at a time: a second tap never races the first withdraw
        guard !sending else { return }
        sending = true
        defer { sending = false }
        do {
            // false: the computer took it first, so there was nothing left to take back
            if try await client.withdraw(id, entry: entry.id) {
                actionFailure = nil
                Haptics.selection()
                // taken back, not yet read back: a failed read says so, never that the withdraw failed
                sentUnread = true
                sentUnreadWasWithdraw = true
            } else {
                actionFailure = AppLocalization.string("That had already gone to Studio, so it couldn’t be taken back.")
            }
        } catch {
            actionFailure = StudioWords.failure(error)
        }
        await reload(client)
    }

    /// The film's video or sound `file`, playing as it arrives rather than
    /// downloaded whole first: the host's preview when it lists one, else,
    /// for a film on the host, the file itself from Studio's engine there,
    /// so a clip plays before its preview is made. Nil when there's nothing
    /// to stream (no preview, a host that sends files only whole, or a
    /// failure): the caller then downloads the preview as before, which
    /// says why there's none.
    func stream(_ file: String, _ client: StudioFilmsClient) async -> AVURLAsset? {
        guard let film else { return nil }
        let preview = film.previews.contains(file)
        guard preview || Self.onHostPlays(film, file) else { return nil }
        if brokenStreams.contains(file) {
            // a stream that broke while playing: the preview's download plays it instead
            if preview { return nil }
            // the engine's file is all there is: Try again streams it afresh
            brokenStreams.remove(file)
        }
        // With no preview listed, the engine's file is all there is: its
        // failure marks the file as a failed preview would (Try again).
        if !preview {
            failedPreviews.remove(file)
            missingPreviews.remove(file)
        }
        do {
            let asset = try await client.stream(id, file: file, preview: preview)
            guard !Task.isCancelled else { return nil }
            if asset == nil, !preview { missingPreviews.insert(file) }
            return asset
        } catch StudioFilmsClient.Failure.gone {
            if !Task.isCancelled, !preview { missingPreviews.insert(file) }
            return nil
        } catch {
            if !Task.isCancelled, !preview { failedPreviews.insert(file) }
            return nil
        }
    }

    /// Files whose stream failed once it was playing (the probe answered, a
    /// later stretch didn't): their preview downloads instead.
    private var brokenStreams: Set<String> = []

    /// A streamed `file`'s player failed after it opened. With a preview
    /// listed, the next load downloads it; without, the file reads as a
    /// failed preview, so Watch and the Shelf offer Try again.
    func streamBroke(_ file: String) {
        brokenStreams.insert(file)
        if film?.previews.contains(file) != true { failedPreviews.insert(file) }
    }

    /// Whether `file` can play on the phone now: the host keeps its preview,
    /// or the film lives on the host, where Studio's engine serves the file.
    func playable(_ file: String) -> Bool {
        guard let film else { return false }
        return film.previews.contains(file) || Self.onHostPlays(film, file)
    }

    /// Whether the host lists a preview of `file`. Loads key on it as well as
    /// on `playable`: a host file whose stream failed waits on its preview,
    /// and the preview's arrival has to start the load again.
    func hasPreview(_ file: String) -> Bool {
        film?.previews.contains(file) == true
    }

    /// A film on the host whose engine serves `file` in a form the phone plays.
    private static func onHostPlays(_ film: StudioFilm, _ file: String) -> Bool {
        film.onHost && StudioFilmsClient.isHostFile(file) && StudioFilmsClient.playsOnPhone(file)
    }

    /// The preview of `file`, downloaded once while Studio is open (a second
    /// caller waits for the same download); nil when the host has none or it failed.
    /// The download stops once every caller waiting on it has gone.
    func preview(_ file: String, _ client: StudioFilmsClient) async -> URL? {
        if let url = previews[file] {
            // Studio opened again (from Places over the Studio tab) clears the previews' folder
            if FileManager.default.fileExists(atPath: url.path) { return url }
            previews[file] = nil
        }
        // A preview the film stopped listing is neither missing nor failed,
        // and a download still running for it answers for nothing now.
        guard film?.previews.contains(file) == true else {
            // a host file's marks are its stream's, not a preview's
            if !(film.map { Self.onHostPlays($0, file) } ?? false) {
                failedPreviews.remove(file)
                missingPreviews.remove(file)
            }
            if let running = downloads[file] {
                downloads[file] = nil
                running.cancel()
            }
            return nil
        }
        let visit = visits
        let download: Task<URL?, Never>
        if let running = downloads[file] {
            download = running
        } else {
            failedPreviews.remove(file)
            missingPreviews.remove(file)
            let filmID = id
            download = Task { @MainActor () -> URL? in
                do {
                    return try await client.preview(filmID, file: file)
                } catch StudioFilmsClient.Failure.gone {
                    // a download nobody waits for no longer speaks for this file
                    if !Task.isCancelled { self.missingPreviews.insert(file) }
                    return nil
                } catch {
                    // Stopped because nobody waits for it any more: not a failure.
                    if !Task.isCancelled { self.failedPreviews.insert(file) }
                    return nil
                }
            }
            downloads[file] = download
        }
        let waiter = UUID()
        waiters[file, default: []].insert(waiter)
        let url = await withTaskCancellationHandler {
            await download.value
        } onCancel: {
            Task { @MainActor in self.leave(file, waiter, download, cancelling: true) }
        }
        leave(file, waiter, download, cancelling: false)
        // the handle stays while anyone still waits on it (a caller that went
        // early isn't the last), so a newcomer joins rather than fetching again
        if waiters[file] == nil, downloads[file] == download { downloads[file] = nil }
        // The page let its previews go while this one came down, or the film
        // stopped listing it meanwhile (its download was let go): it isn't kept.
        guard visit == visits, film?.previews.contains(file) == true else {
            // another waiter on this download may have kept the same file: it goes from the cache
            // too, and nobody joins a download whose file is gone
            if let url, previews[file] == url { previews[file] = nil }
            if downloads[file] == download { downloads[file] = nil }
            if let url { try? FileManager.default.removeItem(at: url) }
            return nil
        }
        if let url { previews[file] = url }
        return url
    }

    /// One caller stops waiting for `file`; the last one to go while it's
    /// still running stops the download.
    private func leave(_ file: String, _ waiter: UUID, _ download: Task<URL?, Never>, cancelling: Bool) {
        guard waiters[file]?.remove(waiter) != nil else { return }
        if waiters[file]?.isEmpty == true { waiters[file] = nil }
        if cancelling, waiters[file] == nil, downloads[file] == download {
            downloads[file] = nil
            download.cancel()
        }
    }

    /// Clears the note once it went into the film's inbox, unless the person
    /// kept writing while it went (those words weren't sent).
    func noteSent(_ sent: String) {
        guard note.trimmingCharacters(in: .whitespacesAndNewlines) == sent else { return }
        note = ""
        noteAt = nil
        noteCut = nil
    }

    /// The page closed: its downloads stop and its previews leave the phone.
    func forgetPreviews() {
        visits += 1
        for download in downloads.values { download.cancel() }
        downloads = [:]
        waiters = [:]
        for url in previews.values { try? FileManager.default.removeItem(at: url) }
        previews = [:]
    }
}

// MARK: - Words

/// Studio's words on the phone, with the host's refusals said plainly.
enum StudioWords {
    static func failure(_ error: Error) -> String {
        switch error {
        case StudioFilmsClient.Failure.refused:
            return AppLocalization.string("This Hermes keeps no films. Studio keeps them on your computer.")
        case StudioFilmsClient.Failure.gone:
            return AppLocalization.string("This film is no longer on your Hermes.")
        case StudioFilmsClient.Failure.full(let detail):
            return detail.flatMap { StudioFilmsClient.text($0) } ?? AppLocalization.string("Your Hermes can’t take more for this film right now.")
        default:
            return AppLocalization.string("Couldn’t reach your Hermes. Try again.")
        }
    }

    /// Where a film lives, as its row in the list names it.
    static func place(onHost: Bool, computerName: String) -> String {
        if onHost { return AppLocalization.string("Your Hermes host") }
        return computerName.isEmpty ? AppLocalization.string("Your computer") : computerName
    }

    /// Which of the film's Cuts it is: its number, else when it was made
    /// (a Studio that doesn't number them yet); nil when it says neither.
    static func version(_ cut: StudioCut) -> String? {
        if let version = cut.version { return self.version(version) }
        return cut.made.map {
            $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: AppLocalization.formattingLocale))
        }
    }

    static func version(_ number: Int) -> String {
        String(format: AppLocalization.string("Version %@"), "\(number)")
    }

    /// The Cut Watch shows, by name. Its version is said only once that very
    /// Cut is in the player, so a stale picture never carries the new number.
    static func cut(_ cut: StudioCut, approved: Bool, loaded: Bool) -> String {
        let name = approved ? AppLocalization.string("Approved Cut") : AppLocalization.string("Working Cut")
        guard loaded, let version = self.version(cut) else { return name }
        return "\(name) · \(version)"
    }

    /// The moment a note is about, and the version it's written on, which
    /// stays the one it was begun on when a newer Cut comes in meanwhile.
    static func note(at seconds: Double, on cut: StudioCut) -> String {
        let at = String(format: AppLocalization.string("Note at %@"), clock(seconds))
        guard let version = self.version(cut) else { return at }
        return "\(at) · \(version)"
    }

    /// Where a change was written: the place, the Cut's version and the moment.
    static func place(_ change: StudioChange) -> String? {
        let parts = [change.seenIn, change.cutVersion.map { version($0) }, change.at.map { clock($0) }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// What a sent change waits on.
    static func waiting(onHost: Bool) -> String {
        onHost ? AppLocalization.string("Waiting for Studio on your Hermes host") : AppLocalization.string("Waiting for Studio on your computer")
    }

    /// Where the film lives, and whether what the phone sends is done now.
    static func home(_ film: StudioFilm) -> String {
        if film.onHost {
            return film.online
                ? AppLocalization.string("This film lives on your Hermes host, where its cuts are made, so what you send is done right away.")
                : AppLocalization.string("Studio’s engine on your Hermes host isn’t running right now. What you send waits until it starts.")
        }
        let computer = place(onHost: false, computerName: film.computerName)
        return film.online
            ? String(format: AppLocalization.string("Studio is open on %@, so what you send is done right away."), computer)
            : String(format: AppLocalization.string("Studio isn’t open on %@. What you send waits until it opens there."), computer)
    }

    /// What an inbox entry did, in a few words.
    static func act(_ op: String) -> String {
        switch op {
        case "change": return AppLocalization.string("Note")
        case "change-edit": return AppLocalization.string("Changed a note")
        case "change-remove": return AppLocalization.string("Removed a note")
        case "submit": return AppLocalization.string("Sent your changes")
        case "approve-cut": return AppLocalization.string("Approved the Cut")
        case "approve-asset": return AppLocalization.string("Approved a file")
        case "decline-asset": return AppLocalization.string("Turned down a file")
        case "add-own": return AppLocalization.string("Added a file")
        case "page-save": return AppLocalization.string("Changed a page")
        default: return AppLocalization.string("Message")
        }
    }

    /// Who wrote a page's newest version.
    static func pageBy(_ by: String) -> String {
        by == "you" ? AppLocalization.string("You wrote the newest version")
            : String(format: AppLocalization.string("Newest version by %@"), by)
    }

    /// Room a page offered for editing keeps for what the person adds: its
    /// text and the text it was opened as both go in one act, measured as
    /// JSON (escapes included), which the host keeps under 64 KB.
    static let editRoomBytes = 4 * 1024

    /// Whether the page can be changed here: saving it with `editRoomBytes` more still fits one act.
    static func editable(_ page: StudioPage) -> Bool {
        !page.local && StudioFilmsClient.actBytes(StudioFilmsClient.savePage(page, text: page.text)) <= StudioFilmsClient.maxActBytes - editRoomBytes
    }

    /// Whether `draft` of `page` can be saved from here, checked before Save rather than after.
    static func savable(_ page: StudioPage, draft: String) -> Bool {
        StudioFilmsClient.fits(StudioFilmsClient.savePage(page, text: draft))
    }

    /// Why a page can only be read here, or nil when it can be changed.
    static func readOnlyReason(_ page: StudioPage) -> String? {
        if page.local { return AppLocalization.string("This page names folders on the computer, so it’s changed in Studio there.") }
        guard editable(page) else { return AppLocalization.string("This page is too long to change on the phone.") }
        return nil
    }

    static func agentState(_ state: String) -> String {
        switch state {
        case "working": return AppLocalization.string("Working")
        case "waiting": return AppLocalization.string("Waiting on you")
        case "gone": return AppLocalization.string("Left", table: .rooms)
        default: return AppLocalization.string("Idle")
        }
    }

    /// What a need asks for: a still, a clip or a sound.
    static func needKind(_ kind: String) -> String {
        switch kind {
        case "image": return AppLocalization.string("A still")
        case "video": return AppLocalization.string("A clip")
        case "audio": return AppLocalization.string("A sound")
        default: return AppLocalization.string("A file")
        }
    }

    static func needSymbol(_ kind: String) -> String {
        switch kind {
        case "image": return "photo"
        case "video": return "film"
        case "audio": return "waveform"
        default: return "doc"
        }
    }

    /// The shape and length a need asks for (16:9 · 4 s), nil when it names neither.
    static func needShape(_ need: StudioNeed) -> String? {
        var parts: [String] = []
        if !need.shape.isEmpty { parts.append(need.shape) }
        if let seconds = need.seconds {
            // Foundation's unit words, so 1 reads "1 second" and each language gets its plural forms.
            let measure = Measurement(value: seconds, unit: UnitDuration.seconds)
            parts.append(measure.formatted(.measurement(width: .wide, usage: .asProvided,
                                                        numberFormatStyle: .number.precision(.fractionLength(0...1)))
                .locale(AppLocalization.formattingLocale)))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Who asked, and the generator the prompt is written for.
    static func needByline(_ need: StudioNeed, by: String) -> String {
        let asked = String(format: AppLocalization.string("Asked by %@"), by)
        guard !need.tool.isEmpty else { return asked }
        return asked + " · " + String(format: AppLocalization.string("Written for %@"), need.tool)
    }

    /// A picture from the Shelf drawn at most `maxPixelSize` on its longer
    /// side, never decoded whole (a small file can hold a huge picture).
    static func picture(at url: URL, maxPixelSize: CGFloat) -> UIImage? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              case .image(let image) = BoundedRemoteImage.decode(data, maxPixelSize: maxPixelSize) else { return nil }
        return image
    }

    /// Seconds as a Cut's clock: 1:05.
    static func clock(_ seconds: Double) -> String {
        // out of a clock's range (a bad record) reads as the start, never a crash
        let whole = seconds.isFinite && seconds > 0 && seconds < 1e9 ? Int(seconds.rounded(.down)) : 0
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

// MARK: - The films

/// Studio's films, over Places or as a tab of its own: the list, and each
/// film pushed from it.
struct V2StudioScreen: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let appState: AppState
    /// A tab of its own (Settings > Appearance > Tabs): no Close, and a
    /// switch to another dashboard reads that one's films rather than closing.
    let inTab: Bool
    @Environment(\.dismiss) private var dismiss
    /// The films pushed over the list: the one Places opened, then any the person opens.
    @State private var path: [StudioFilmSummary]
    @StateObject private var model = StudioFilmsModel()
    /// Taken once as Studio opens, so after a switch to another dashboard its
    /// reads are refused rather than asking the new one for this one's films.
    @State private var client: StudioFilmsClient
    /// The dashboard the films were read from, taken with the client: a bot's film chat opens there.
    @State private var dashboardID: UUID?
    /// The switch the client was taken in: once another dashboard (or a sign-out) takes over behind Studio, its
    /// films can't be read here any more, so Studio closes rather than keep offering a Try again that can't work.
    /// Kept as state, like the client: a parent's re-render made by that same switch never moves it forward.
    @State private var visit: UInt64

    /// `opening`: a film Places' preview was tapped on, pushed from the start.
    init(appState: AppState, inTab: Bool = false, opening: StudioFilmSummary? = nil) {
        self.appState = appState
        self.inTab = inTab
        _path = State(initialValue: opening.map { [$0] } ?? [])
        _client = State(initialValue: appState.studioFilmsClient)
        _dashboardID = State(initialValue: appState.activeDashboardID)
        _visit = State(initialValue: appState.dashboardSwitchGeneration)
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
                .navigationTitle(AppLocalization.string("Studio"))
                .navigationBarTitleDisplayMode(inTab ? .large : .inline)
                .toolbar {
                    if !inTab {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(AppLocalization.string("Close")) { dismiss() }
                        }
                    }
                }
                .navigationDestination(for: StudioFilmSummary.self) { film in
                    V2StudioFilmPage(client: client, summary: film,
                                     dashboard: AppState.dashboardPreferenceBucket(dashboardID)) { session, profile in
                        // the chat opens in Conduit's chats, on the bot's profile, and Studio gets out of the way (below)
                        appState.openStudioFilmChatInChats(session: session, profile: profile, dashboardID: dashboardID)
                    } leave: { page in
                        // the Room's chat is kept while its film's page is open, so coming back to the Room shows it
                        // at once; a page's leaving closes it only once no other page's Room shows it
                        appState.closeStudioRoomChat(ownedBy: page)
                    }
                }
        }
        // the Room's film chat draws with the app's own views, which read it from here
        .environmentObject(appState)
        // the Room's chat went to Conduit's chats (Open Chat, or a call from its composer): Studio over the app
        // closes so it shows; a tab stays where it is
        .onReceive(appState.$studioOpensChatGeneration.dropFirst()) { _ in
            if !inTab { dismiss() }
        }
        .task {
            // what a download still finishing after the last close wrote goes too, off the main thread; a film's
            // page lets its own previews go when it closes (forgetPreviews), so pushing one keeps them
            await AppState.clearStudioPreviews()
            await model.reload(client)
        }
        // a switch behind Studio (a notification for another dashboard opens its chat) or a sign-out: what's under
        // Studio is another Hermes now, and the chat the person tapped shows
        .onReceive(appState.$dashboardSwitchGeneration) { now in
            guard now != visit else { return }
            guard !Self.closesWhenBehindChanges(inTab: inTab) else { return dismiss() }
            // a tab stays, back at its list, empty until the new dashboard has taken over (below): the one
            // left's films never show under it, also while it's offline
            path = []
            model.forget()
        }
        // The generation publishes before it's stored, and the dashboard and its connection come after it: a
        // client made then would be the one left's, refusing every read.
        .onChange(of: appState.activeDashboardID) { _, _ in adoptSwitch() }
        .onChange(of: appState.isConnected) { _, _ in adoptSwitch() }
    }

    /// Whether Studio over the app closes when another dashboard, or a
    /// sign-out behind it, takes over: it reads the films the dashboard it
    /// opened on has, so it closes; a tab of its own stays and takes the new
    /// dashboard's films (#4646, #4765).
    static func closesWhenBehindChanges(inTab: Bool) -> Bool { !inTab }

    /// A tab takes the new dashboard's films, from the list, once it's connected.
    private func adoptSwitch() {
        guard inTab, appState.isConnected, appState.dashboardSwitchGeneration != visit else { return }
        visit = appState.dashboardSwitchGeneration
        client = appState.studioFilmsClient
        dashboardID = appState.activeDashboardID
        path = []
        model.forget()
        Task { await model.reload(client) }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let words):
            StudioMessage(text: words) {
                Task { await model.reload(client) }
            }
        case .loaded where model.films.isEmpty:
            // a film the computer opens after this shows up on Refresh
            StudioMessage(text: AppLocalization.string("Films you open in Conduit Studio on your computer, and the ones your bots make on your Hermes host, show up here."),
                          action: AppLocalization.string("Refresh")) {
                Task { await model.reload(client) }
            }
        case .loaded:
            List(model.films) { film in
                NavigationLink(value: film) {
                    StudioFilmRow(film: film)
                }
            }
            .refreshable { await model.reload(client) }
        }
    }
}

private struct StudioFilmRow: View {
    let film: StudioFilmSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: film.title)
                .scaledFont(.body.weight(.semibold))
                .lineLimit(2)
            HStack(spacing: 6) {
                Circle()
                    .fill(film.online ? Color.green : Color.secondary.opacity(0.5))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(verbatim: StudioWords.place(onHost: film.onHost, computerName: film.computerName))
                if film.waiting > 0 {
                    Text(verbatim: String(format: AppLocalization.string("Waiting: %lld"), film.waiting))
                        .foregroundStyle(Color.conduitAccent)
                }
            }
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private struct StudioMessage: View {
    let text: String
    var action = AppLocalization.string("Try again")
    let retry: (() -> Void)?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "film.stack")
                .scaledFont(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .scaledFont(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let retry {
                Button(action, action: retry)
                    .buttonStyle(.bordered)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - A film

private enum StudioPlace: String, CaseIterable, Identifiable {
    case watch, changes, shelf, plan, room

    var id: String { rawValue }

    var title: String {
        switch self {
        case .watch: return AppLocalization.string("Watch")
        case .changes: return AppLocalization.string("Your changes")
        case .shelf: return AppLocalization.string("Shelf")
        // Studio's own word: the shared "Plan" is Pulse's (an intention, "Vorhaben")
        case .plan: return AppLocalization.string("Plan@@studio")
        case .room: return AppLocalization.string("Room", table: .rooms)
        }
    }
}

struct V2StudioFilmPage: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// Studio's own, taken once as it opened (see V2StudioScreen).
    let client: StudioFilmsClient
    let summary: StudioFilmSummary
    /// The dashboard the film is on, which its Room's choices are kept under.
    let dashboard: String
    /// Opens a bot's film chat from the Room (V2StudioScreen closes Studio for it).
    let openChat: (_ session: String, _ profile: String?) -> Void
    /// The page went, or its Room shows no film chat: the chat its Room
    /// opened, kept across its places, goes.
    let leave: (_ page: UUID) -> Void
    @StateObject private var model: StudioFilmModel
    @State private var place = StudioPlace.watch
    /// This page, as the opener of its Room's chat.
    @State private var page = UUID()

    init(client: StudioFilmsClient, summary: StudioFilmSummary, dashboard: String,
         openChat: @escaping (_ session: String, _ profile: String?) -> Void,
         leave: @escaping (_ page: UUID) -> Void) {
        self.client = client
        self.summary = summary
        self.dashboard = dashboard
        self.openChat = openChat
        self.leave = leave
        _model = StateObject(wrappedValue: StudioFilmModel(id: summary.id))
    }

    var body: some View {
        VStack(spacing: 0) {
            // five places don't fit a segmented control's width with their names whole
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(StudioPlace.allCases) { place in
                        let chosen = self.place == place
                        Button { self.place = place } label: {
                            Text(verbatim: place.title)
                                .scaledFont(.subheadline.weight(chosen ? .semibold : .regular))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(chosen ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.1),
                                            in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.vertical, 8)
            if let film = model.film {
                Text(verbatim: StudioWords.home(film))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                // the same words from an act and a read show once
                ForEach([model.actionFailure, model.failure == model.actionFailure || model.sentUnread ? nil : model.failure].compactMap { $0 }, id: \.self) { failure in
                    Text(verbatim: failure)
                        .scaledFont(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                }
                // what the person did went in; only the read after it didn't answer, so it isn't said as a failure
                if model.sentUnread {
                    Text(verbatim: model.sentUnreadNote)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                }
                switch place {
                case .watch: StudioWatch(film: film, model: model, client: client)
                case .changes: StudioChanges(film: film, model: model, client: client, dashboard: dashboard)
                case .shelf: StudioShelf(film: film, model: model, client: client)
                case .plan: StudioPlan(film: film, model: model, client: client)
                case .room: StudioRoom(film: film, model: model, client: client, dashboard: dashboard, page: page, openChat: openChat,
                                       leaveFilmChat: { leave(page) })
                }
            } else if let failure = model.failure {
                StudioMessage(text: failure) {
                    Task { await model.reload(client) }
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(model.film?.title ?? summary.title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // The film keeps changing while its computer works on it: read it again every little while.
            while !Task.isCancelled {
                await model.reload(client)
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
        // its previews go with the page, so opening the film again doesn't keep a second copy
        .onDisappear {
            model.forgetPreviews()
            leave(page)
        }
    }
}

// MARK: - Watch

private struct StudioWatch: View {
    let film: StudioFilm
    @ObservedObject var model: StudioFilmModel
    let client: StudioFilmsClient
    @State private var showsApproved = false
    @State private var player: AVPlayer?
    @State private var shownFile: String?
    /// Counts Try again, so a failed download is asked for again.
    @State private var attempt = 0
    /// Watches a streamed player for a stretch the host stops sending.
    @State private var streamWatch: NSKeyValueObservation?
    @FocusState private var writing: Bool

    /// The Approved Cut when it's picked, or when it's the only Cut there is.
    private var showingApproved: Bool {
        guard film.approved != nil else { return false }
        return film.working == nil || showsApproved
    }

    private var cut: StudioCut? {
        showingApproved ? film.approved : film.working
    }

    /// What the player waits on: the Cut's file, whether the host has its
    /// preview yet (it may come after Watch opens) and Try again.
    private var loadKey: String {
        guard let cut else { return "" }
        return "\(cut.file)|\(model.playable(cut.file))|\(model.hasPreview(cut.file))|\(attempt)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if film.approved != nil, film.working != nil {
                    Picker(AppLocalization.string("Watch"), selection: $showsApproved) {
                        Text(verbatim: AppLocalization.string("Working Cut")).tag(false)
                        Text(verbatim: AppLocalization.string("Approved Cut")).tag(true)
                    }
                    .pickerStyle(.segmented)
                }
                if let cut {
                    // the very Cut in the player, so what's noted is on the version it names
                    Text(verbatim: StudioWords.cut(cut, approved: showingApproved,
                                                   loaded: player != nil && shownFile == cut.file))
                        .scaledFont(.subheadline.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("studio.watch.version")
                }
                screen
                if let cut, !showingApproved {
                    noteBox(cut)
                    approve(cut)
                }
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
        .task(id: loadKey) { await load() }
        .onDisappear { player?.pause() }
    }

    @ViewBuilder
    private var screen: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(Color.black)
            if let player, shownFile == cut?.file {
                VideoPlayer(player: player)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else if let cut, model.failedPreviews.contains(cut.file) {
                VStack(spacing: 10) {
                    Text(verbatim: AppLocalization.string("Couldn’t reach your Hermes. Try again."))
                        .scaledFont(.callout)
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                    Button(AppLocalization.string("Try again")) { attempt += 1 }
                        .buttonStyle(.bordered)
                        .tint(.white)
                }
                .padding()
            } else if let cut, model.playable(cut.file), !model.missingPreviews.contains(cut.file) {
                ProgressView().tint(.white)
            } else {
                VStack(spacing: 10) {
                    Text(verbatim: AppLocalization.string("No preview of this Cut yet."))
                        .scaledFont(.callout)
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                    // listed, but the host had no file: it may come with the next one
                    if let cut, model.missingPreviews.contains(cut.file) {
                        Button(AppLocalization.string("Try again")) { attempt += 1 }
                            .buttonStyle(.bordered)
                            .tint(.white)
                    }
                }
                .padding()
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
    }

    private func noteBox(_ cut: StudioCut) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(AppLocalization.string("A note for this moment"), text: $model.note, axis: .vertical)
                .lineLimit(1...5)
                .focused($writing)
                .textFieldStyle(.roundedBorder)
                .onChange(of: writing) { _, now in
                    // The moment, and the Cut, where it stood when the person began writing.
                    if now, model.noteAt == nil {
                        player?.pause()
                        model.noteAt = currentSeconds
                        model.noteCut = cut
                    } else if !now, model.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        // nothing written: the next note takes its own moment
                        model.noteAt = nil
                        model.noteCut = nil
                    }
                }
            HStack {
                Text(verbatim: StudioWords.note(at: model.noteAt ?? currentSeconds, on: model.noteCut ?? cut))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(AppLocalization.string("Add note")) {
                    let words = model.note.trimmingCharacters(in: .whitespacesAndNewlines)
                    let on = model.noteCut ?? cut
                    let at = model.noteAt ?? currentSeconds
                    Task {
                        if await model.send(StudioFilmsClient.noteOnCut(on, frame: on.frame(at: at), text: words), client) {
                            model.noteSent(words)
                            writing = false
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.sending)
            }
        }
    }

    @ViewBuilder
    private func approve(_ cut: StudioCut) -> some View {
        if let approved = film.approved, approved.key != nil, approved.key == cut.key {
            Label(AppLocalization.string("This Cut is approved."), systemImage: "checkmark.seal.fill")
                .scaledFont(.callout)
                .foregroundStyle(.green)
        } else {
            Button {
                Task { await model.send(StudioFilmsClient.approveCut(cut), client) }
            } label: {
                Label(AppLocalization.string("Approve this Cut"), systemImage: "checkmark.seal")
            }
            .buttonStyle(.bordered)
            .disabled(model.sending)
        }
    }

    private var currentSeconds: Double {
        let seconds = player?.currentTime().seconds ?? 0
        return seconds.isFinite ? seconds : 0
    }

    private func load() async {
        // The same Cut already playing keeps playing where it is.
        if let cut, shownFile == cut.file, player != nil { return }
        // Another Cut, or none: the one playing stops now, not once the next has come.
        player?.pause()
        player = nil
        shownFile = nil
        guard let cut else { return }
        let key = loadKey
        // played as it arrives; a host that sends files only whole gets the download
        if let asset = await model.stream(cut.file, client) {
            guard key == loadKey, !Task.isCancelled else { return }
            let item = AVPlayerItem(asset: asset)
            let file = cut.file
            streamWatch = item.observe(\.status, options: [.new]) { item, _ in
                guard item.status == .failed else { return }
                Task { @MainActor in streamBroke(file) }
            }
            player = AVPlayer(playerItem: item)
            shownFile = cut.file
            return
        }
        guard key == loadKey, !Task.isCancelled else { return }
        guard let url = await model.preview(cut.file, client), key == loadKey, !Task.isCancelled else { return }
        player = AVPlayer(url: url)
        shownFile = cut.file
    }

    /// The streamed `file` stopped playing: its preview downloads instead
    /// (a load again), or, with none, Try again shows.
    private func streamBroke(_ file: String) {
        guard shownFile == file else { return }
        streamWatch = nil
        player?.pause()
        player = nil
        shownFile = nil
        model.streamBroke(file)
        if model.hasPreview(file) { attempt += 1 }
    }
}

// MARK: - Your changes

private struct StudioChanges: View {
    let film: StudioFilm
    @ObservedObject var model: StudioFilmModel
    let client: StudioFilmsClient
    let dashboard: String
    @ObservedObject private var rooms = StudioRoomChoicesStore.shared

    var body: some View {
        let agent = StudioRoomPick.sendsTo(film.agents, rooms.choices(dashboard: dashboard, film: film.id))
        List {
            Section {
                if film.drafts.isEmpty {
                    Text(verbatim: AppLocalization.string("No changes waiting to be sent."))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(film.drafts) { change in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: change.text)
                            if let line = StudioWords.place(change) {
                                Text(verbatim: line)
                                    .scaledFont(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            Button(AppLocalization.string("Remove"), role: .destructive) {
                                Task { await model.send(StudioFilmsClient.removeChange(change.id), client) }
                            }
                            .disabled(model.sending)
                        }
                    }
                    Button {
                        Task { await model.send(StudioFilmsClient.submitAll(to: agent), client) }
                    } label: {
                        // the agent they go to, by name, so nothing goes to another by surprise
                        Label(agent.map { String(format: AppLocalization.string("Send all to %@"), $0.name) }
                                ?? AppLocalization.string("Send all"), systemImage: "paperplane.fill")
                    }
                    .disabled(model.sending)
                }
            } header: {
                Text(verbatim: AppLocalization.string("Not sent yet"))
            }
            if !film.inbox.isEmpty {
                Section {
                    ForEach(Array(film.inbox.reversed())) { entry in
                        StudioInboxRow(entry: entry, onHost: film.onHost) {
                            Task { await model.withdraw(entry, client) }
                        }
                        .disabled(model.sending)
                    }
                } header: {
                    Text(verbatim: AppLocalization.string("Sent from this phone"))
                }
            }
        }
        .refreshable { await model.reload(client) }
    }
}

private struct StudioInboxRow: View {
    let entry: StudioInboxEntry
    /// The film lives on the Hermes host: what waits, waits for Studio's engine there.
    var onHost = false
    let withdraw: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: StudioWords.act(entry.op))
                    .scaledFont(.subheadline.weight(.semibold))
                if let text = entry.text {
                    Text(verbatim: text)
                        .scaledFont(.subheadline)
                        .lineLimit(3)
                }
                Text(verbatim: state)
                    .scaledFont(.caption)
                    .foregroundStyle(entry.state == .refused ? Color.red : Color.secondary)
            }
            Spacer(minLength: 0)
            if entry.state == .waiting {
                Button(AppLocalization.string("Withdraw"), action: withdraw)
                    .buttonStyle(.borderless)
                    .scaledFont(.caption)
            }
        }
        .padding(.vertical, 2)
        // the words sent stay the person's: a page edit or note the computer
        // turned down is copied back out whole, not lost behind three lines
        .contextMenu {
            if let text = entry.text {
                Button {
                    UIPasteboard.general.string = text
                } label: {
                    Label(AppLocalization.string("Copy"), systemImage: "doc.on.doc")
                }
            }
        }
    }

    private var state: String {
        switch entry.state {
        case .waiting: return StudioWords.waiting(onHost: onHost)
        case .applied: return AppLocalization.string("Done")
        case .refused:
            return entry.why.map { String(format: AppLocalization.string("Not done: %@"), $0) }
                ?? AppLocalization.string("Not done")
        }
    }

    private var symbol: String {
        switch entry.state {
        case .waiting: return "clock"
        case .applied: return "checkmark.circle.fill"
        case .refused: return "exclamationmark.circle.fill"
        }
    }

    private var tint: Color {
        switch entry.state {
        case .waiting: return .secondary
        case .applied: return .green
        case .refused: return .red
        }
    }
}

// MARK: - Shelf

private struct StudioShelf: View {
    let film: StudioFilm
    @ObservedObject var model: StudioFilmModel
    let client: StudioFilmsClient
    @State private var declining: StudioShelfItem?
    @State private var why = ""
    @State private var opened: StudioShelfItem?

    private var items: [StudioShelfItem] {
        film.shelf.filter { !$0.declined }
    }

    var body: some View {
        List {
            if !film.needs.isEmpty {
                Section(AppLocalization.string("For you")) {
                    ForEach(film.needs) { need in
                        StudioNeedRow(need: need, by: film.agentName(need.by), model: model, client: client)
                    }
                }
            }
            Section {
                StudioAddOwn(model: model, client: client)
            }
            if items.isEmpty {
                Text(verbatim: AppLocalization.string("Nothing on the Shelf yet."))
                    .foregroundStyle(.secondary)
            }
            ForEach(items) { item in
                StudioShelfRow(item: item, film: film, model: model, client: client,
                               open: { opened = item },
                               approve: { Task { await model.send(StudioFilmsClient.approveAsset(item.id), client) } },
                               decline: {
                                   why = ""
                                   declining = item
                               })
            }
        }
        .refreshable { await model.reload(client) }
        .alert(AppLocalization.string("Turn this down?"), isPresented: Binding(
            get: { declining != nil },
            set: { if !$0 { declining = nil } }
        )) {
            TextField(AppLocalization.string("What should change (optional)"), text: $why)
            Button(AppLocalization.string("Cancel"), role: .cancel) { declining = nil }
            Button(AppLocalization.string("Turn down"), role: .destructive) {
                if let item = declining {
                    Task { await model.send(StudioFilmsClient.declineAsset(item.id, why: why), client) }
                }
                declining = nil
            }
        }
        .sheet(item: $opened) { item in
            StudioShelfPreview(item: item, model: model, client: client)
        }
    }
}

// MARK: - Plan

private struct StudioPlan: View {
    let film: StudioFilm
    @ObservedObject var model: StudioFilmModel
    let client: StudioFilmsClient
    @State private var opened: StudioPage?

    var body: some View {
        List {
            if film.pages.isEmpty {
                Text(verbatim: AppLocalization.string("The Plan has no pages yet."))
                    .foregroundStyle(.secondary)
            }
            ForEach(film.pages) { page in
                Button { opened = page } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: page.name)
                            .scaledFont(.body.weight(.semibold))
                        if !page.by.isEmpty {
                            Text(verbatim: StudioWords.pageBy(page.by))
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .refreshable { await model.reload(client) }
        .sheet(item: $opened) { page in
            StudioPageSheet(name: page.name, model: model, client: client)
        }
    }
}

/// A Plan page to read, and to change in place.
private struct StudioPageSheet: View {
    let name: String
    @ObservedObject var model: StudioFilmModel
    let client: StudioFilmsClient
    @Environment(\.dismiss) private var dismiss
    /// The page as it was when editing began, the base Studio checks the save against.
    @State private var editing: StudioPage?
    @State private var draft = ""

    /// The page as the film has it now.
    private var page: StudioPage? {
        model.film?.pages.first { $0.name == name }
    }

    var body: some View {
        NavigationStack {
            Group {
                if editing != nil {
                    TextEditor(text: $draft)
                        .scaledFont(.body)
                        .padding(.horizontal, 12)
                        // what's typed while Save goes would be closed away unsent
                        .disabled(model.sending)
                } else if let page {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if let reason = StudioWords.readOnlyReason(page) {
                                Text(verbatim: reason)
                                    .scaledFont(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Text(verbatim: page.text)
                                .scaledFont(.body)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(16)
                    }
                } else {
                    Text(verbatim: AppLocalization.string("That page is no longer in the film."))
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
            // an unsaved change isn't swiped away; Cancel lets it go
            .interactiveDismissDisabled(editing.map { draft != $0.text } ?? false)
            .toolbar {
                if let editing {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(AppLocalization.string("Cancel")) { self.editing = nil }
                            // a save on its way closes the editor it came from, not a later one
                            .disabled(model.sending)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(AppLocalization.string("Save")) {
                            let text = draft
                            Task {
                                if await model.send(StudioFilmsClient.savePage(editing, text: text), client) {
                                    self.editing = nil
                                }
                            }
                        }
                        .disabled(model.sending || draft == editing.text || !StudioWords.savable(editing, draft: draft))
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(AppLocalization.string("Done")) { dismiss() }
                    }
                    if let page, StudioWords.editable(page) {
                        ToolbarItem(placement: .primaryAction) {
                            Button(AppLocalization.string("Edit")) {
                                draft = page.text
                                editing = page
                            }
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                // said while typing, so Save isn't the first the person hears of it
                // the edit's own size first: an earlier act's words would leave a disabled Save unexplained
                if let failure = editing.flatMap({ StudioWords.savable($0, draft: draft) ? nil
                    : AppLocalization.string("That’s too long to send from the phone. Shorten it, or change it in Studio on your computer.") }) ?? model.actionFailure {
                    Text(verbatim: failure)
                        .scaledFont(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(.bar)
                } else if editing == nil, model.sentUnread {
                    // the save went in; the page shows it once a read answers
                    Text(verbatim: model.sentUnreadNote)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(.bar)
                }
            }
        }
    }
}

// MARK: - Room

/// Whose conversation the Room shows: the one picked since it opened, else
/// the one the person has it open on, else the first agent with one to show
/// (a bot's film chat, or one Studio runs), else the first. Hidden agents
/// are never it.
enum StudioRoomPick {
    static func shown(_ agents: [StudioAgent], picked: String?, _ choices: StudioRoomChoices = .init()) -> StudioAgent? {
        let listed = choices.shown(agents)
        if let picked, let agent = listed.first(where: { $0.id == picked }) { return agent }
        return choices.opener(agents) ?? listed.first { $0.talk != .toolsOnly } ?? listed.first
    }

    /// Who Send all goes to: the agent the Room opens on, even one that's
    /// away (it's named on the button), else the first listed Studio can wake
    /// now, else the first still here. With none, Studio says so.
    static func sendsTo(_ agents: [StudioAgent], _ choices: StudioRoomChoices) -> StudioAgent? {
        if let opener = choices.opener(agents) { return opener }
        let here = choices.shown(agents).filter { $0.state != "gone" }
        return here.first { $0.live } ?? here.first
    }
}

/// Each agent's state, and the chosen one's conversation in the Room itself:
/// a bot's film chat live with its composer, or a conversation Studio runs
/// (Eric 2026-12-19: going out to the chat and back "sucks").
private struct StudioRoom: View {
    let film: StudioFilm
    @ObservedObject var model: StudioFilmModel
    let client: StudioFilmsClient
    let dashboard: String
    /// The film page, which opens the Room's film chat (V2StudioFilmPage).
    let page: UUID
    /// Opens a bot's film chat in Conduit's chats (Studio closes for it).
    let openChat: (_ session: String, _ profile: String?) -> Void
    /// The Room shows no bot's film chat (another kind of agent, or none):
    /// the one it showed, and an open still under way, go.
    let leaveFilmChat: () -> Void
    @ObservedObject private var rooms = StudioRoomChoicesStore.shared
    /// The conversation chosen since the Room opened; coming back opens the person's own first again.
    @State private var picked: String?
    @State private var arranging = false

    private var choices: StudioRoomChoices {
        rooms.choices(dashboard: dashboard, film: film.id)
    }

    var body: some View {
        if film.agents.isEmpty {
            List {
                Text(verbatim: AppLocalization.string("No agent has joined this film yet."))
                    .foregroundStyle(.secondary)
            }
            .refreshable { await model.reload(client) }
            .onAppear(perform: leaveFilmChat)
        } else {
            let shown = StudioRoomPick.shown(film.agents, picked: picked, choices)
            VStack(spacing: 0) {
                agentsBar(shown: shown)
                if let shown, !shown.status.isEmpty {
                    Text(verbatim: shown.status)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                }
                Divider()
                conversation(shown)
            }
            // The conversation on screen stays the one on screen: an agent joining, or a choice made here or on
            // another device, counts from the next time the Room opens.
            .onChange(of: shown?.id, initial: true) { _, _ in
                if let shown, shown.talk != .toolsOnly { picked = shown.id }
            }
            .sheet(isPresented: $arranging) {
                StudioRoomAgentsSheet(model: model, filmID: film.id, dashboard: dashboard)
            }
        }
    }

    @ViewBuilder
    private func conversation(_ shown: StudioAgent?) -> some View {
        if let shown {
            switch shown.talk {
            case .docked(let chatName, let session, let profile):
                StudioRoomFilmChat(agent: shown.name, chatName: chatName, session: session,
                                   profile: profile, page: page, openChat: openChat)
                    .id(session)
            case .stream:
                StudioAgentChat(agentID: shown.id, model: model, client: client)
                    .id(shown.id)
                    .onAppear(perform: leaveFilmChat)
            case .toolsOnly:
                Spacer(minLength: 0)
                    .onAppear(perform: leaveFilmChat)
            }
        } else {
            Text(verbatim: AppLocalization.string("Every agent is hidden."))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear(perform: leaveFilmChat)
        }
    }

    /// The agents by name and state, in the person's order; tapping one shows
    /// its conversation, holding one keeps or hides it, and the last button
    /// arranges them all.
    private func agentsBar(shown: StudioAgent?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(choices.shown(film.agents)) { agent in
                    let chosen = agent.id == shown?.id
                    Button {
                        Haptics.selection()
                        picked = agent.id
                    } label: {
                        HStack(spacing: 6) {
                            Text(verbatim: agent.name)
                                .scaledFont(.subheadline.weight(chosen ? .semibold : .regular))
                            Text(verbatim: StudioWords.agentState(agent.state))
                                .scaledFont(.caption)
                                .foregroundStyle(agent.state == "working" ? Color.accentColor : Color.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(chosen ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.1),
                                    in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                    .contextMenu {
                        StudioRoomAgentActions(agent: agent, agents: film.agents, filmID: film.id, dashboard: dashboard)
                    }
                }
                Button {
                    Haptics.light()
                    arranging = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .scaledFont(.subheadline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.secondary.opacity(0.1), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Agents in Room"))
                .accessibilityIdentifier("studio.room.agents")
            }
            .padding(.horizontal, 16)
        }
        .padding(.vertical, 8)
    }
}

/// What the person can choose for one agent, from its name in the Room and
/// from its row in Agents in Room.
private struct StudioRoomAgentActions: View {
    let agent: StudioAgent
    let agents: [StudioAgent]
    let filmID: String
    let dashboard: String
    @ObservedObject private var rooms = StudioRoomChoicesStore.shared

    var body: some View {
        // an agent with no conversation here has nothing to open on
        if agent.talk != .toolsOnly {
            Toggle(isOn: Binding(
                get: { rooms.choices(dashboard: dashboard, film: filmID).opener(agents)?.id == agent.id },
                set: { on in
                    Haptics.selection()
                    rooms.change(dashboard: dashboard, film: filmID) { $0.open(on: on ? agent : nil) }
                }
            )) {
                Label(AppLocalization.string("Opens first@@studio"), systemImage: "pin")
            }
        }
        Button {
            Haptics.selection()
            rooms.change(dashboard: dashboard, film: filmID) { $0.hide(agent, among: agents) }
        } label: {
            Label(AppLocalization.string("Hide"), systemImage: "eye.slash")
        }
    }
}

/// Agents in Room: the film's agents with handles to put them in order, the
/// one the Room opens on, and the hidden ones to bring back. Only this list
/// changes; nothing is sent to the film.
private struct StudioRoomAgentsSheet: View {
    @ObservedObject var model: StudioFilmModel
    let filmID: String
    let dashboard: String
    @ObservedObject private var rooms = StudioRoomChoicesStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // read from the model, so an agent that joins while it's open is listed
        let agents = model.film?.agents ?? []
        let choices = rooms.choices(dashboard: dashboard, film: filmID)
        let hidden = agents.filter { choices.isHidden($0) }
        let opener = choices.opener(agents)?.id
        NavigationStack {
            ConduitList {
                Section {
                    ForEach(choices.shown(agents)) { agent in
                        HStack(spacing: 12) {
                            words(agent, opensFirst: agent.id == opener)
                            Spacer(minLength: 8)
                            Menu {
                                StudioRoomAgentActions(agent: agent, agents: agents, filmID: filmID, dashboard: dashboard)
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(String(format: AppLocalization.string("%@: %@"),
                                                       AppLocalization.string("More"), agent.name))
                        }
                    }
                    .onMove { source, destination in
                        rooms.change(dashboard: dashboard, film: filmID) {
                            $0.move(fromOffsets: source, toOffset: destination, among: agents)
                        }
                    }
                } footer: {
                    Text(verbatim: AppLocalization.string("Room opens on the agent marked Opens first, whichever conversation you viewed last. Send all goes to that agent too."))
                }
                if !hidden.isEmpty {
                    Section {
                        ForEach(hidden) { agent in
                            HStack(spacing: 12) {
                                words(agent, opensFirst: false)
                                Spacer(minLength: 8)
                                Button(AppLocalization.string("Unhide")) {
                                    Haptics.selection()
                                    rooms.change(dashboard: dashboard, film: filmID) { $0.unhide(agent) }
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(String(format: AppLocalization.string("%@: %@"),
                                                           AppLocalization.string("Unhide"), agent.name))
                            }
                        }
                    } header: {
                        Text(verbatim: AppLocalization.string("Hidden"))
                    } footer: {
                        Text(verbatim: AppLocalization.string("Hiding an agent only takes it off this list. Its conversation and its work stay."))
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle(AppLocalization.string("Agents in Room"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
        }
    }

    private func words(_ agent: StudioAgent, opensFirst: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: agent.name)
                .scaledFont(.body)
            Text(verbatim: [StudioWords.agentState(agent.state),
                            opensFirst ? AppLocalization.string("Opens first@@studio") : nil]
                .compactMap { $0 }.joined(separator: " · "))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A Hermes bot's film chat in the Room: followed live and drawn by the
/// pane beside a chat, with the chat's own composer
/// (AppState+StudioRoomChat.swift). Where it can't open, it says why, with
/// Try Again and the way it opened before, in Conduit's chats.
private struct StudioRoomFilmChat: View {
    @EnvironmentObject private var appState: AppState
    let agent: String
    let chatName: String
    let session: String
    let profile: String?
    /// The film page whose leaving closes it.
    let page: UUID
    let openChat: (_ session: String, _ profile: String?) -> Void
    @State private var opening = true
    /// Why it couldn't open; nil when it showed and was closed since (a
    /// switch elsewhere took it), which offers the same ways back.
    @State private var failure: String?

    var body: some View {
        let live = appState.studioRoomChat.flatMap { $0.answers(to: session) ? $0 : nil }
        Group {
            // Until Hermes sends it, as it was last seen, while the profile
            // switches and the chat resumes: one pane, so its rows stay put
            // as the followed copy takes over.
            if let chat = live ?? appState.studioRoomOpening(for: session)?.saved {
                V2BesideChatPane(chat: chat, inStudioRoom: true, standsInWhileOpening: live == nil)
            } else if opening || appState.studioRoomOpening(for: session) != nil {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 12) {
                    if let failure {
                        Text(verbatim: failure)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    Button(AppLocalization.string("Try Again")) {
                        Task { await open() }
                    }
                    .buttonStyle(.bordered)
                    Button {
                        Haptics.light()
                        openChat(session, profile)
                    } label: {
                        Label(String(format: AppLocalization.string("Open %@"), chatName),
                              systemImage: "bubble.left.and.bubble.right")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityHint(String(format: AppLocalization.string("Talk with %1$@ in the chat “%2$@” in your chats."),
                                              agent, chatName))
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Opens it, or, back from another place, finds it still kept (only
        // the film page's leave lets it go) and shows it at once.
        .task { await open() }
    }

    private func open() async {
        failure = nil
        opening = true
        // Its own task: going to another place doesn't cancel it, and coming
        // back waits on the same one.
        failure = await appState.showStudioRoomChat(session: session, profile: profile, title: chatName,
                                                    dashboardID: appState.activeDashboardID, owner: page)
        opening = false
    }
}

/// The Room's conversation with an agent Studio runs, and a line to it.
private struct StudioAgentChat: View {
    let agentID: String
    @ObservedObject var model: StudioFilmModel
    let client: StudioFilmsClient
    @State private var text = ""

    private var agent: StudioAgent? {
        model.film?.agents.first { $0.id == agentID }
    }

    private var lines: [StudioChatLine] {
        model.film?.chats[agentID] ?? []
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if lines.isEmpty {
                        Text(verbatim: AppLocalization.string("Nothing said yet."))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        StudioChatBubble(line: line, agent: agent?.name ?? "")
                            .id(index)
                    }
                }
                .padding(16)
            }
            .refreshable { await model.reload(client) }
            .onAppear { reader.scrollTo(lines.count - 1, anchor: .bottom) }
            .onChange(of: lines.count) { _, count in
                withAnimation { reader.scrollTo(count - 1, anchor: .bottom) }
            }
        }
        // a failed send, or one in that a read hasn't shown yet, is said above the places (V2StudioFilmPage)
        .safeAreaInset(edge: .bottom) {
            HStack(alignment: .bottom) {
                TextField(AppLocalization.string("Message"), text: $text, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                Button(AppLocalization.string("Send")) {
                    guard let agent else { return }
                    let said = text
                    Task {
                        if await model.send(StudioFilmsClient.say(agent, text: said), client),
                           text == said {
                            text = ""
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.sending || agent == nil
                          || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(12)
            .background(.bar)
        }
    }
}

private struct StudioChatBubble: View {
    let line: StudioChatLine
    /// The agent this conversation is with, named for VoiceOver.
    let agent: String

    /// Who said it, for VoiceOver: the side and tint say it to the eye.
    private var spoken: String {
        switch line.by {
        case "you": return String(format: AppLocalization.string("You: %@"), line.text)
        case "studio": return String(format: AppLocalization.string("%@: %@"), AppLocalization.string("Studio"), line.text)
        default: return agent.isEmpty ? line.text : String(format: AppLocalization.string("%@: %@"), agent, line.text)
        }
    }

    var body: some View {
        let mine = line.by == "you"
        HStack {
            if mine { Spacer(minLength: 40) }
            Text(verbatim: line.text)
                .scaledFont(line.by == "studio" ? .caption : .body)
                .foregroundStyle(line.by == "studio" ? .secondary : .primary)
                .textSelection(.enabled)
                .padding(.horizontal, line.by == "studio" ? 0 : 12)
                .padding(.vertical, line.by == "studio" ? 0 : 8)
                .background(line.by == "studio" ? Color.clear
                            : mine ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 14))
            if !mine { Spacer(minLength: 40) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: spoken))
    }
}

/// A file from the phone as Studio takes it: a picture in a format the film
/// doesn't take (HEIC) is made a JPEG, judged by its bytes as the composer
/// does; a sound picked in Files is copied out of its folder first. The
/// caller sends it, and `model.add` removes it.
enum StudioPick {
    typealias File = (url: URL, name: String)

    enum Refusal: Error { case tooLarge }

    static func file(from item: PhotosPickerItem) async throws -> File? {
        let pickedType = item.supportedContentTypes.first
        if let picked = try? await item.loadTransferable(type: PickedMediaFile.self) {
            return still(picked.url, name: picked.originalName)
        }
        // Some stills only hand over their bytes, as the composer finds.
        // A clip never takes this path: it would be held whole in memory.
        guard pickedType?.conforms(to: .image) == true,
              let data = try? await item.loadTransferable(type: Data.self), !data.isEmpty else { return nil }
        guard data.count <= StudioFilmsClient.maxUploadBytes else { throw Refusal.tooLarge }
        let name = AttachmentTypePolicy.filename(suggested: nil, type: pickedType)
        guard let url = try? AttachmentStaging.destination(for: name),
              (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        return still(url, name: name)
    }

    /// A staged file as the film takes it. The bytes decide, not the name:
    /// a HEIC named .png is made a JPEG, and a PNG named .heic goes as .png.
    /// A clip, a sound or anything that isn't a picture goes as it is.
    static func still(_ url: URL, name: String) -> File? {
        let named = UTType(filenameExtension: url.pathExtension)
        if let named, named.conforms(to: .audiovisualContent) { return (url, name) }
        guard let type = AttachmentStaging.imageType(at: url) else { return (url, name) }
        guard AttachmentTypePolicy.needsJPEGTranscode(type) else {
            return (url, AttachmentTypePolicy.pictureFilename(name, type: type))
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let jpeg = jpegName(name)
        guard let out = try? AttachmentStaging.destination(for: jpeg),
              AttachmentStaging.writeJPEG(from: url, to: out) else { return nil }
        return (out, jpeg)
    }

    /// A file picked in Files, copied out of its folder away from the main
    /// thread; one past what a film takes is refused before it's copied.
    static func file(fromFiles url: URL) async throws -> File? {
        try await Task.detached(priority: .userInitiated) { () throws -> File? in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size <= StudioFilmsClient.maxUploadBytes else { throw Refusal.tooLarge }
            let name = url.lastPathComponent
            guard let out = try? AttachmentStaging.destination(for: name),
                  (try? FileManager.default.copyItem(at: url, to: out)) != nil else { return nil }
            return (out, name)
        }.value
    }

    /// `IMG_0001.HEIC` as the JPEG it's sent as.
    static func jpegName(_ original: String) -> String {
        // ".heic" has no stem (NSString reads a leading dot as part of the name).
        let base = (original as NSString).deletingPathExtension
        return (base.isEmpty || base.hasPrefix(".") ? "Photo" : base) + ".jpg"
    }
}

/// Something an agent asked the person to make: the prompt to copy, and the
/// file that fills it, from Photos (or Files for a sound).
private struct StudioNeedRow: View {
    let need: StudioNeed
    let by: String
    @ObservedObject var model: StudioFilmModel
    let client: StudioFilmsClient
    @State private var picked: PhotosPickerItem?
    @State private var importing = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(StudioWords.needKind(need.kind), systemImage: StudioWords.needSymbol(need.kind))
                .scaledFont(.subheadline.weight(.semibold))
            if let shape = StudioWords.needShape(need) {
                Text(verbatim: shape)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(verbatim: need.prompt)
                .scaledFont(.callout)
                .textSelection(.enabled)
            if !need.note.isEmpty {
                Text(verbatim: need.note)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(verbatim: StudioWords.needByline(need, by: by))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if !need.fillable {
                // a kind this phone doesn't know (a newer Studio's) is given on the computer
                Text(verbatim: AppLocalization.string("Add this one in Studio on your computer."))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button {
                    UIPasteboard.general.string = need.prompt
                    copied = true
                } label: {
                    Text(verbatim: copied ? AppLocalization.string("Copied") : AppLocalization.string("Copy prompt"))
                }
                .buttonStyle(.bordered)
                if need.pickable {
                    PhotosPicker(selection: $picked, matching: need.kind == "video" ? .videos : .images,
                                 preferredItemEncoding: .compatible) {
                        Text(verbatim: AppLocalization.string("Add from Photos"))
                    }
                    .buttonStyle(.borderedProminent)
                } else if need.kind == "audio" {
                    Button(AppLocalization.string("Add a sound…")) { importing = true }
                        .buttonStyle(.borderedProminent)
                }
                Spacer(minLength: 0)
            }
            .disabled(model.sending)
            .scaledFont(.subheadline)
        }
        .padding(.vertical, 4)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            copied = false
        }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            Task { await model.add(need: need.id, client) { try await StudioPick.file(from: item) } }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            switch result {
            case .success(let url):
                Task { await model.add(need: need.id, client) { try await StudioPick.file(fromFiles: url) } }
            case .failure(let error):
                // Closing Files without a pick says nothing; anything else is said.
                if (error as? CocoaError)?.code != .userCancelled { model.couldNotRead() }
            }
        }
    }
}

/// The person's own stills and clips, from Photos, for the Shelf.
private struct StudioAddOwn: View {
    @ObservedObject var model: StudioFilmModel
    let client: StudioFilmsClient
    @State private var picked: PhotosPickerItem?

    var body: some View {
        PhotosPicker(selection: $picked, matching: .any(of: [.images, .videos]), preferredItemEncoding: .compatible) {
            Label(model.uploading ? AppLocalization.string("Sending…") : AppLocalization.string("Add your own…"),
                  systemImage: "plus")
        }
        .disabled(model.sending)
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            Task { await model.add(need: nil, client) { try await StudioPick.file(from: item) } }
        }
    }
}

private struct StudioShelfRow: View {
    let item: StudioShelfItem
    let film: StudioFilm
    @ObservedObject var model: StudioFilmModel
    let client: StudioFilmsClient
    let open: () -> Void
    let approve: () -> Void
    let decline: () -> Void
    @State private var thumbnail: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: open) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.15))
                        if let thumbnail {
                            Image(uiImage: thumbnail)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Image(systemName: symbol)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: item.title)
                            .scaledFont(.body.weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(2)
                        Text(verbatim: byline)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                        if !item.note.isEmpty {
                            Text(verbatim: item.note)
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.plain)
            if item.isOpen {
                HStack {
                    Button(AppLocalization.string("Approve"), action: approve)
                        .buttonStyle(.borderedProminent)
                    Button(AppLocalization.string("Turn down"), action: decline)
                        .buttonStyle(.bordered)
                    Spacer()
                }
                .disabled(model.sending)
                .scaledFont(.subheadline)
            } else if item.approved {
                Label(AppLocalization.string("Approved"), systemImage: "checkmark.seal.fill")
                    .scaledFont(.caption)
                    .foregroundStyle(.green)
            }
        }
        .padding(.vertical, 4)
        // a preview the sheet fetched again after a failed thumbnail shows here too
        .task(id: "\(item.file)|\(film.previews.contains(item.file))|\(model.previews[item.file] != nil)") {
            guard item.kind == "image", let url = await model.preview(item.file, client), !Task.isCancelled else { return }
            // read and decoded off the main thread, so a scroll through the Shelf never waits on it
            let picture = await Task.detached(priority: .utility) {
                StudioWords.picture(at: url, maxPixelSize: 192)
            }.value
            guard !Task.isCancelled else { return }
            thumbnail = picture
        }
    }

    private var byline: String {
        let by = item.mine ? AppLocalization.string("Yours") : item.by
        return "\(by) · v\(item.version)"
    }

    private var symbol: String {
        switch item.kind {
        case "video": return "film"
        case "audio": return "waveform"
        case "image": return "photo"
        default: return "doc"
        }
    }
}

private struct StudioShelfPreview: View {
    let item: StudioShelfItem
    @ObservedObject var model: StudioFilmModel
    let client: StudioFilmsClient
    @Environment(\.dismiss) private var dismiss
    @State private var url: URL?
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var tried = false
    /// Counts Try again after a failed download.
    @State private var attempt = 0
    /// The attempt whose stream is playing: a preview listed meanwhile doesn't restart it.
    @State private var streamedAttempt: Int?
    /// Watches a streamed player for a stretch the host stops sending.
    @State private var streamWatch: NSKeyValueObservation?

    private var available: Bool {
        model.playable(item.file)
    }

    /// The stream this attempt opened stopped playing: the preview
    /// downloads instead (a load again), or, with none, Try again shows.
    private func streamBroke(_ run: Int) {
        guard run == attempt, streamedAttempt == run else { return }
        streamWatch = nil
        player?.pause()
        player = nil
        streamedAttempt = nil
        model.streamBroke(item.file)
        if model.hasPreview(item.file) { attempt += 1 } else { tried = true }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let player {
                    VideoPlayer(player: player)
                        .accessibilityIdentifier("studio.shelf.player")
                } else if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .accessibilityLabel(Text(verbatim: item.title))
                        .accessibilityIdentifier("studio.shelf.picture")
                } else if tried, model.failedPreviews.contains(item.file) {
                    VStack(spacing: 10) {
                        Text(verbatim: AppLocalization.string("Couldn’t reach your Hermes. Try again."))
                            .foregroundStyle(.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                        Button(AppLocalization.string("Try again")) {
                            tried = false
                            attempt += 1
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                    }
                    .padding()
                } else if tried {
                    VStack(spacing: 10) {
                        Text(verbatim: AppLocalization.string("No preview of this file yet."))
                            .foregroundStyle(.white.opacity(0.75))
                        // listed, but the host had no file: it may come with the next one
                        if model.missingPreviews.contains(item.file) {
                            Button(AppLocalization.string("Try again")) {
                                tried = false
                                attempt += 1
                            }
                            .buttonStyle(.bordered)
                            .tint(.white)
                        }
                    }
                } else {
                    ProgressView().tint(.white)
                }
            }
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
        }
        // Comes back by itself when the host's preview appears or goes.
        .task(id: "\(attempt)-\(available)-\(model.hasPreview(item.file))") {
            if streamedAttempt == attempt, player != nil { return }
            streamedAttempt = nil
            player?.pause()
            player = nil
            url = nil
            image = nil
            tried = false
            // A video or a sound plays as it arrives, never downloaded whole first; a host
            // that sends files only whole, or a picture, gets the download as before.
            if item.kind == "video" || item.kind == "audio", let asset = await model.stream(item.file, client) {
                guard !Task.isCancelled else { return }
                let streamed = AVPlayerItem(asset: asset)
                let run = attempt
                streamWatch = streamed.observe(\.status, options: [.new]) { streamed, _ in
                    guard streamed.status == .failed else { return }
                    Task { @MainActor in streamBroke(run) }
                }
                let player = AVPlayer(playerItem: streamed)
                self.player = player
                player.play()
                tried = true
                streamedAttempt = attempt
                return
            }
            guard !Task.isCancelled else { return }
            url = await model.preview(item.file, client)
            guard !Task.isCancelled else { return }
            if let url, item.kind == "image" {
                // a 2048 px decode, off the main thread: the sheet is up and answering before the picture lands
                let picture = await Task.detached(priority: .userInitiated) {
                    StudioWords.picture(at: url, maxPixelSize: 2048)
                }.value
                guard !Task.isCancelled else { return }
                image = picture
            }
            if let url, item.kind == "video" || item.kind == "audio" {
                let player = AVPlayer(url: url)
                self.player = player
                player.play()
            }
            tried = true
        }
        .onDisappear { player?.pause() }
        // A video or a picture turns with the phone (issues 4641, 5184); a sound keeps the app's portrait.
        .turnsWithPhone(item.kind != "audio")
    }
}
