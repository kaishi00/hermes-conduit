//
//  PageCardBlock.swift
//  Conduit
//
//  A Live Page in a reply (`::page{id=…}`, PagesClient): drawn as a
//  `::preview` page is (HTMLPreviewBlock: the same room, Interact and tap to
//  open full screen), read from the chat's own profile on its dashboard and
//  given its storage. A page the host no longer has, or a host without
//  pages, shows a small card that says so.
//

import SwiftUI

/// A Live Page a reply shows: where it's read and its storage.
struct HostedPage {
    let id: String
    /// The version the reply named; nil follows the page's current one.
    let version: Int?
    let client: PagesClient
    let storage: PageStorage
}

/// The storage each page a row shows keeps while the row lives, so a
/// redraw doesn't hand the page a new one (and its web view an old one).
@MainActor
final class PageStorageCache {
    private var kept: [String: PageStorage] = [:]

    func storage(for id: String, client: PagesClient, readOnly: Bool, dashboard: UUID?) -> PageStorage {
        let key = [dashboard?.uuidString ?? "", client.profile, id, readOnly ? "r" : "w"].joined(separator: "|")
        if let storage = kept[key] { return storage }
        let storage = PageStorage(pageID: id, client: client, readOnly: readOnly)
        kept[key] = storage
        return storage
    }

    /// Reload: the next page drawn gets a new storage, which reads the
    /// host's data again (another device may have changed it).
    func reset() {
        kept.removeAll()
    }
}

/// Which pages are kept cards, as this launch has read them, so a row drawn
/// again draws the right one at once.
@MainActor
enum PageKinds {
    private static var cards: [String: Bool] = [:]

    static func key(_ id: String, client: PagesClient, dashboard: UUID?) -> String {
        [dashboard?.uuidString ?? "", client.profile, id].joined(separator: "|")
    }

    static func isCard(_ key: String) -> Bool? { cards[key] }
    static func note(_ key: String, isCard: Bool) { cards[key] = isCard }
}

struct PageCardBlock: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let directive: PageDirective
    /// False while the streaming reply may still be writing this line.
    var isComplete = true

    @Environment(\.gatewayMediaFiles) private var gatewayMediaFiles
    @State private var storages = PageStorageCache()
    /// Whether the page is a kept card; nil until the host says.
    @State private var readKind: Bool?
    /// Why the host didn't say, until Try Again asks it once more.
    @State private var unread: HTMLPreviewDocuments.Failure?
    @State private var asks = 0

    var body: some View {
        if let client = gatewayMediaFiles?.pagesClient {
            let key = PageKinds.key(directive.id, client: client, dashboard: gatewayMediaFiles?.dashboardID)
            let isCard = PageKinds.isCard(key) ?? readKind
            Group {
                if isCard == true, isComplete {
                    KeptCardBlock(directive: directive, client: client, listsAll: gatewayMediaFiles?.currentAppState)
                        .id("\(key)|\(directive.version ?? 0)")
                } else if isCard == nil, isComplete, let unread {
                    PageUnavailableCard(reason: .read(unread)) { asks += 1 }
                } else {
                    // Until the kind is known it waits as it does for a line still being written.
                    page(client, isKnown: isCard != nil)
                }
            }
            .task(id: "\(key)|\(isComplete)|\(asks)") {
                guard isComplete, PageKinds.isCard(key) == nil else { return }
                readKind = nil
                unread = nil
                do {
                    let isCard = try await client.meta(directive.id).summary.isCard
                    guard !Task.isCancelled else { return }
                    PageKinds.note(key, isCard: isCard)
                    readKind = isCard
                } catch {
                    guard !Task.isCancelled else { return }
                    // Never taken for an HTML page: a card would be drawn as one from then on.
                    unread = error as? PagesClient.Failure == .gone ? .gone
                        : .failed(String(PagesListModel.describe(error).prefix(512)))
                }
            }
        } else {
            PageUnavailableCard(reason: .notAvailable)
        }
    }

    private func page(_ client: PagesClient, isKnown: Bool) -> some View {
        // A reply that names a version shows that one as it was: its
        // page reads its data but can't change it.
        let storage = storages.storage(for: directive.id, client: client, readOnly: directive.version != nil,
                                       dashboard: gatewayMediaFiles?.dashboardID)
        return HTMLPreviewBlock(
            path: "",
            gatewayMediaDataURL: nil,
            isComplete: isComplete && isKnown,
            hosted: HostedPage(id: directive.id, version: directive.version, client: client, storage: storage)
        ) {
            // A very large reply shows sources while it streams: the page
            // isn't gone, it's drawn once the reply settles.
            PageUnavailableCard(reason: .notDrawn)
        }
    }
}

/// Where a Live Page can't be drawn: the host no longer has it, or keeps
/// none.
struct PageUnavailableCard: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared

    enum Reason {
        case read(HTMLPreviewDocuments.Failure)
        case notAvailable
        /// The surface shows sources for now: the card names the page and
        /// gives no reason.
        case notDrawn
    }

    let reason: Reason
    var retry: (() -> Void)? = nil

    /// Try Again shows for a read that may work the next time; a page gone
    /// from the host won't come back.
    var offersRetry: Bool {
        guard retry != nil, case .read(let failure) = reason else { return false }
        return failure != .gone
    }

    var detail: String? {
        switch reason {
        case .notDrawn: return nil
        case .notAvailable: return AppLocalization.string("Live Pages need a newer Conduit plugin on your Hermes host.", table: .chat)
        case .read(.gone): return AppLocalization.string("Page no longer on the host", table: .chat)
        case .read(.tooLarge): return AppLocalization.string("This page is too large to show here.", table: .chat)
        case .read(.unreachable): return AppLocalization.string("Live Pages couldn't load", table: .chat)
        case .read(.failed(let message)): return message
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "macwindow.badge.plus")
                .scaledFont(.body)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(AppLocalization.string("Live Page", table: .chat))
                    .scaledFont(.subheadline.weight(.semibold))
                if let detail {
                    Text(verbatim: detail)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if let retry, offersRetry {
                Button("Try Again", action: retry)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("livePages.retryCard")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Color.secondary.opacity(0.20), lineWidth: 1) }
        .accessibilityElement(children: retry == nil ? .combine : .contain)
    }
}