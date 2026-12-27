//
//  GuestMessageMedia.swift
//  Conduit
//
//  What a guest message carries besides its words (guest access stage 3): the
//  owner's pictures, voice messages and files, fetched and checked by
//  GuestDownloads; the cards a reply showed; and a placeholder per picture the
//  owner couldn't offer. The desktop's twin is components/guest/GuestMedia.tsx.
//

import SwiftUI
import UIKit

/// A message's files: pictures in a grid, voice messages as players, videos and other files as rows.
struct GuestFilesView: View {
    let files: [GuestFile]
    var missingPictures: Int = 0
    let downloads: GuestDownloads?

    var body: some View {
        if let downloads {
            content(downloads)
        } else if !files.isEmpty {
            Text(verbatim: GuestFileWords.unavailable).scaledFont(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func content(_ downloads: GuestDownloads) -> some View {
        let pictures = files.filter { $0.kind == .image }
        // A video is a file row: a tap opens it in Conduit's viewer, which plays it (the sound row can't).
        let sounds = files.filter { $0.kind == .audio }
        let others = files.filter { $0.kind == .file || $0.kind == .video }
        VStack(alignment: .leading, spacing: 8) {
            // The grid draws four tiles at most, so the pictures go four to a grid: every one shows.
            ForEach(Self.pictureGroups(pictures, missing: missingPictures), id: \.self) { group in
                PictureGridLayout {
                    ForEach(group, id: \.self) { tile in
                        if let file = pictures.first(where: { $0.offer == tile }) {
                            GuestPictureTile(file: file, downloads: downloads)
                        } else {
                            GuestMissingPicturesTile()
                        }
                    }
                }
                .frame(maxWidth: 320)
            }
            ForEach(sounds) { file in
                GuestSoundRow(file: file, downloads: downloads)
            }
            ForEach(others) { file in
                GuestFileRow(file: file, downloads: downloads)
            }
        }
    }
}

extension GuestFilesView {
    /// The picture tiles, four to a grid: each picture by its offer, then a placeholder for each
    /// one the owner couldn't offer (`missing:<n>`, at most 64, as the page reads them).
    static func pictureGroups(_ pictures: [GuestFile], missing: Int) -> [[String]] {
        let tiles = pictures.map(\.offer) + (0..<min(max(missing, 0), GuestFilesProtocol.maxMissingPictures)).map { "missing:\($0)" }
        return stride(from: 0, to: tiles.count, by: 4).map { Array(tiles[$0..<min($0 + 4, tiles.count)]) }
    }
}

/// The words a file row says for an outcome that isn't ready.
enum GuestFileWords {
    static var unavailable: String { AppLocalization.string("No longer available", table: .rooms) }
    static var failed: String { AppLocalization.string("This file couldn't be opened.") }

    static func trouble(_ outcome: GuestDownloads.Outcome) -> String? {
        switch outcome {
        case .unavailable: unavailable
        case .failed: failed
        case .none, .fetching, .ready: nil
        }
    }

    /// How a press for a file ended when it brought none, and which file: VoiceOver's cursor may be elsewhere by then.
    static func spokenTrouble(_ outcome: GuestDownloads.Outcome, name: String) -> String? {
        trouble(outcome).map { "\($0) \(name)" }
    }

    /// Tries a file again and says it if that brought none, unless the tile or row it was pressed on has gone.
    @MainActor
    static func retry(_ file: GuestFile, _ downloads: GuestDownloads) -> Task<Void, Never> {
        Task {
            await downloads.fetch(file)
            sayTrouble(file, downloads)
        }
    }

    @MainActor
    static func sayTrouble(_ file: GuestFile, _ downloads: GuestDownloads) {
        guard !Task.isCancelled, let words = spokenTrouble(downloads.outcome(file), name: file.name) else { return }
        ChatAnnouncement.post(words, first: true)
    }
}

struct GuestPictureTile: View {
    let file: GuestFile
    @ObservedObject var downloads: GuestDownloads
    @State private var image: UIImage?
    @State private var undecodable = false
    @State private var retrying: Task<Void, Never>?

    enum Press: Equatable {
        case open(URL)
        case retry
    }

    /// What a press on the tile does; nil while the picture is on its way, or gone.
    static func press(_ outcome: GuestDownloads.Outcome) -> Press? {
        switch outcome {
        case .ready(let url): .open(url)
        case .failed: .retry
        case .none, .fetching, .unavailable: nil
        }
    }

    /// What VoiceOver says after the picture's name: nothing once it shows.
    static func spokenState(_ outcome: GuestDownloads.Outcome, isDrawn: Bool, undecodable: Bool) -> String {
        if let trouble = GuestFileWords.trouble(outcome) { return trouble }
        guard case .ready = outcome else { return AppLocalization.string("Loading…") }
        if undecodable { return GuestFileWords.failed }
        return isDrawn ? "" : AppLocalization.string("Loading…")
    }

    var body: some View {
        let outcome = downloads.outcome(file)
        let press = Self.press(outcome)
        // One button whatever the outcome, so VoiceOver's cursor stays on the tile through a retry. It's called one
        // only while a press does something.
        Button {
            switch press {
            case .open(let url): _ = MediaPreviewPresenter.shared.present(fileURL: url, title: file.name)
            case .retry: retrying = GuestFileWords.retry(file, downloads)
            case nil: break
            }
        } label: {
            tile(outcome)
        }
        .buttonStyle(.plain)
        .task(id: file.offer) { await downloads.fetch(file) }
        .accessibilityLabel(Text(verbatim: file.name))
        .accessibilityValue(Text(verbatim: Self.spokenState(outcome, isDrawn: image != nil, undecodable: undecodable)))
        .accessibilityHint(press == .retry ? Text(AppLocalization.string("Try Again")) : Text(verbatim: ""))
        .accessibilityAddTraits(.isImage)
        .accessibilityRemoveTraits(press == nil ? .isButton : [])
        // Nor does a keyboard stop at it then. Not `disabled`, which would dim the words.
        .accessibilityRespondsToUserInteraction(press != nil)
        .onDisappear { retrying?.cancel() }
    }

    private func tile(_ outcome: GuestDownloads.Outcome) -> some View {
        ZStack {
            Rectangle().fill(.quaternary)
            switch outcome {
            case .ready(let url):
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if undecodable {
                    Text(verbatim: GuestFileWords.failed).scaledFont(.caption2).foregroundStyle(.secondary).padding(6)
                } else {
                    // A small copy, decoded off the main actor: an owner's 16 MB photo never decodes whole.
                    ProgressView().task(id: url) {
                        image = await ImageGalleryThumbnails.image(at: url)
                        undecodable = image == nil
                    }
                }
            case .unavailable:
                Text(verbatim: GuestFileWords.unavailable).scaledFont(.caption2).foregroundStyle(.secondary).padding(6)
            case .failed:
                Text(verbatim: GuestFileWords.failed).scaledFont(.caption2).foregroundStyle(.tint).padding(6)
            case .none, .fetching:
                ProgressView()
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
    }
}

/// A picture the owner couldn't offer (too big, or gone from its folder).
struct GuestMissingPicturesTile: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            VStack(spacing: 4) {
                Image(systemName: "photo").foregroundStyle(.secondary)
                Text(AppLocalization.string("Picture not available", table: .rooms))
                    .scaledFont(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(6)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("guest.missing-picture")
    }
}

/// A voice message: fetched as it's drawn, then played in place. Videos are file rows, opened in the viewer.
struct GuestSoundRow: View {
    let file: GuestFile
    @ObservedObject var downloads: GuestDownloads
    @State private var retrying: Task<Void, Never>?

    var body: some View {
        let outcome = downloads.outcome(file)
        // A stack, not a Group: the row goes when all of it does, not when its button turns into the wait.
        VStack(alignment: .leading, spacing: 0) {
            switch outcome {
            case .ready(let url):
                InlineAudioClipView(id: "guest:" + file.offer, name: file.name, filename: file.name, style: .card, opening: false,
                                    load: { () async -> Data? in try? Data(contentsOf: url) },
                                    openFull: { _ = MediaPreviewPresenter.shared.present(fileURL: url, title: file.name) })
            case .unavailable:
                Text(verbatim: GuestFileWords.unavailable).scaledFont(.footnote).foregroundStyle(.secondary)
            case .failed:
                Button(GuestFileWords.failed) { retrying = GuestFileWords.retry(file, downloads) }
                .scaledFont(.footnote)
                // Several can fail: VoiceOver says which file, too.
                .accessibilityValue(Text(verbatim: file.name))
                .accessibilityHint(Text(AppLocalization.string("Try Again")))
            case .none, .fetching:
                HStack { ProgressView(); Text(verbatim: file.name).scaledFont(.footnote).foregroundStyle(.secondary) }
            }
        }
        .task(id: file.offer) { await downloads.fetch(file) }
        .onDisappear { retrying?.cancel() }
    }
}

/// Any other file: fetched on a tap, then opened in the preview (a file of someone else's is
/// shown or shared, never run).
struct GuestFileRow: View {
    let file: GuestFile
    @ObservedObject var downloads: GuestDownloads
    /// The tap's wait to open the file: dropped when the row goes, so it never opens over another screen.
    @State private var opening: Task<Void, Never>?

    var body: some View {
        let outcome = downloads.outcome(file)
        VStack(alignment: .leading, spacing: 2) {
            Button {
                // A second tap while it's coming changes nothing: the first opens it once it's here.
                guard Self.startsWait(opening) else { return }
                opening = Task {
                    await open()
                    // A cancelled wait leaves the handle alone: a newer tap may hold it now.
                    if Self.shouldClearOpening(cancelled: Task.isCancelled) { opening = nil }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: file.kind == .video ? "film" : "doc")
                    Text(verbatim: PastedText.shownName(file.name)).lineLimit(1)
                    Spacer(minLength: 8)
                    if case .fetching = outcome {
                        ProgressView()
                    } else {
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                            .foregroundStyle(.secondary)
                    }
                }
                .scaledFont(.subheadline)
                .padding(10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            switch outcome {
            case .unavailable:
                Text(verbatim: GuestFileWords.unavailable).scaledFont(.caption).foregroundStyle(.secondary)
            case .failed:
                Text(verbatim: GuestFileWords.failed).scaledFont(.caption).foregroundStyle(.secondary)
            default:
                EmptyView()
            }
        }
        .onDisappear { opening?.cancel() }
    }

    /// A tap starts a wait when none is running, or the one held was cancelled (the row went away).
    static func startsWait(_ opening: Task<Void, Never>?) -> Bool {
        opening == nil || opening?.isCancelled == true
    }

    /// A wait that finished clears the handle only if it wasn't cancelled: a newer tap may hold it now.
    static func shouldClearOpening(cancelled: Bool) -> Bool {
        !cancelled
    }

    private func open() async {
        // A download already on its way is waited for (fetch joins it), so a tap after the row came back still opens it.
        await downloads.fetch(file)
        guard !Task.isCancelled else { return }
        if case .ready(let url) = downloads.outcome(file) { _ = MediaPreviewPresenter.shared.present(fileURL: url, title: file.name) }
        GuestFileWords.sayTrouble(file, downloads)
    }
}

extension GuestCards {
    // Here rather than with the type, which the Watch app compiles too: it draws no cards.
    var richCards: [RichCard] {
        guard let cards = raw["cards"],
              let any = try? JSONSerialization.jsonObject(with: cards.encoded(), options: [.fragmentsAllowed]) else { return [] }
        return RichCard.cards(raw: any)
    }
}

/// The cards a reply showed. A card's buttons and follow-ups go as the guest's own messages;
/// nothing calls the owner's routes (`tap` is nil).
struct GuestCardsView: View {
    let cards: GuestCards
    let chat: String
    let canSend: Bool
    let send: @MainActor (String) -> Void

    var body: some View {
        let rich = cards.richCards
        VStack(alignment: .leading, spacing: 10) {
            if !rich.isEmpty {
                RichCardsView(cards: rich)
                    .environment(\.richCardActions, Self.context(chat: chat, canSend: canSend, send: send))
            } else if let markdown = cards.markdown {
                MarkdownText(source: markdown)
            }
            if !cards.next.isEmpty {
                CapabilityFlowLayout(spacing: 8) {
                    ForEach(Array(cards.next.enumerated()), id: \.offset) { _, text in
                        Button(text) { send(text) }
                            .buttonStyle(.bordered)
                            .disabled(!canSend)
                            .accessibilityIdentifier("guest.card-next")
                    }
                }
            }
        }
    }

    static func context(chat: String, canSend: Bool, send: @escaping @MainActor (String) -> Void) -> RichCardActionContext {
        RichCardActionContext(sessionIDs: [chat], chat: "guest:" + chat, canSend: canSend, composer: nil, send: send, tap: nil)
    }
}
