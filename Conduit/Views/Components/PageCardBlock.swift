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

struct PageCardBlock: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let directive: PageDirective
    /// False while the streaming reply may still be writing this line.
    var isComplete = true

    @Environment(\.gatewayMediaFiles) private var gatewayMediaFiles
    @State private var storages = PageStorageCache()

    var body: some View {
        if let client = gatewayMediaFiles?.pagesClient {
            // A reply that names a version shows that one as it was: its
            // page reads its data but can't change it.
            let storage = storages.storage(for: directive.id, client: client, readOnly: directive.version != nil,
                                           dashboard: gatewayMediaFiles?.dashboardID)
            HTMLPreviewBlock(
                path: "",
                gatewayMediaDataURL: nil,
                isComplete: isComplete,
                hosted: HostedPage(id: directive.id, version: directive.version, client: client, storage: storage)
            ) {
                // A very large reply shows sources while it streams: the page
                // isn't gone, it's drawn once the reply settles.
                PageUnavailableCard(reason: .notDrawn)
            }
        } else {
            PageUnavailableCard(reason: .notAvailable)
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