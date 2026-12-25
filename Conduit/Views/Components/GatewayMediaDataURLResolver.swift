//
//  GatewayMediaDataURLResolver.swift
//  Conduit
//
//  A stable presentation dependency for gateway `MEDIA:` resolution.
//
//  Assistant/user Markdown content needs `AppState.gatewayMediaDataURL`
//  for gateway-hosted images, but capturing AppState (or building a fresh
//  closure each body evaluation) inside a settled row would either
//  subscribe the row to every AppState publish — invalidating hundreds of
//  settled rows on each streaming tick — or defeat SwiftUI's Equatable
//  gating because closures never compare equal. This resolver is a small
//  object with a stable identity per profile: rows hold it as a plain
//  reference, compare it by identity, and build the per-call closure
//  inside their own body.
//
//  AppState owns the canonical instance (see
//  `AppState.gatewayMediaResolver`) so ChatView's FIRST body pass already
//  has a resolver — no nil → resolver invalidation pass over the settled
//  transcript after appear. The appState reference is weak because the
//  AppState-cached resolver would otherwise retain its owner in a cycle;
//  AppState outlives every view that holds the resolver.
//

import AVFoundation
import SwiftUI

/// A picture the plugin finds for a card by what it shows
/// (card_pictures.py): the card comes first, and its file is there once a
/// search has found it, so a read waits for it instead of taking the first
/// "no such file".
enum CardPictureWait {
    /// The waits between its reads: the search gives up after about half a minute.
    static let seconds: [Double] = [1, 2, 3, 4, 6, 8, 12]

    static func waits(for path: String) -> Bool {
        let parts = path.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        return parts.count > 2 && Array(parts.suffix(3).prefix(2)) == ["cache", "conduit-pictures"]
    }

    /// `read`, again after each wait while Hermes says the file isn't there.
    @MainActor
    static func read(
        _ path: String,
        pause: (Double) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
        read: () async -> GatewayMediaRead
    ) async -> GatewayMediaRead {
        var answer = await read()
        guard waits(for: path) else { return answer }
        for wait in seconds {
            guard case .gone = answer else { return answer }
            do { try await pause(wait) } catch { return .failed }
            answer = await read()
        }
        return answer
    }
}

/// A gateway file read: its data URL, or why there's none.
enum GatewayMediaRead: Equatable, Sendable {
    case dataURL(String)
    /// Hermes answered and can't give it: gone, unreadable or too large.
    case gone
    /// Hermes couldn't be asked just now; a later ask may read it.
    case failed

    /// An HTTP status saying the file itself can't be given, rather than
    /// that the gateway is in trouble (408, 429 and 5xx).
    static func isRefusal(status: Int) -> Bool {
        (400..<500).contains(status) && status != 408 && status != 429
    }
}

/// Whose files a resolver reads: a dashboard's, as one of its profiles.
struct GatewayMediaOwner: Hashable {
    let dashboardID: UUID?
    let profile: String
}

@MainActor
final class GatewayMediaDataURLResolver {
    /// Where the files are read.
    enum Source: Equatable {
        /// Hermes' own file routes, as the profile.
        case hermes
        /// Files sent into a group room, which the plugin stored
        /// (`/room-files/data-url`): pictures since plugin 0.142, any type
        /// since 0.143. Nothing else the host holds.
        case roomFiles
    }

    /// Which of a room's files a `.roomFiles` resolver reads: Hermes'
    /// own attachments, and the plugin's stored pictures and other files,
    /// each only where the host takes that read. A file it can't read
    /// stays a name, as on an older plugin.
    struct RoomFileReads: Equatable {
        var hermesAttachments = false
        var pluginPictures = false
        var pluginFiles = false

        func reads(_ file: Attachment) -> Bool {
            if GroupRoomFilesClient.isHermesAttachment(file) { return hermesAttachments }
            guard GroupRoomFilesClient.isStoredFile(file) else { return false }
            return file.kind == .image ? pluginPictures : pluginFiles
        }
    }

    private weak var appState: AppState?
    let profile: String
    let source: Source
    /// For `.roomFiles`: which files it reads.
    let roomFileReads: RoomFileReads
    /// Dashboard this resolver was built for: a retained resolver must never
    /// start a request against a different server after a switch.
    let dashboardID: UUID?
    /// Reads another combined dashboard's files through its kept
    /// connection (its Artifacts in All), rather than the one on screen's.
    let readsKeptDashboard: Bool

    init(appState: AppState, profile: String, source: Source = .hermes, roomFileReads: RoomFileReads = RoomFileReads()) {
        self.appState = appState
        self.profile = profile
        self.source = source
        self.roomFileReads = roomFileReads
        self.dashboardID = appState.activeDashboardID
        readsKeptDashboard = false
    }

    /// Another combined dashboard's files, read through its kept connection
    /// while it has one.
    init(appState: AppState, profile: String, keptDashboardID: UUID) {
        self.appState = appState
        self.profile = profile
        source = .hermes
        roomFileReads = RoomFileReads()
        dashboardID = keptDashboardID
        readsKeptDashboard = true
    }

    var currentAppState: AppState? {
        guard let appState, bridge(in: appState) != nil || !readsKeptDashboard,
              readsKeptDashboard || appState.activeDashboardID == dashboardID || farRuntime(appState) != nil
        else { return nil }
        return appState
    }

    /// The runtime of the dashboard it was built for, when that's another
    /// combined dashboard's surface on screen (a far group chat opened in
    /// place, no-switch stage 2): its reads run on that runtime.
    private func farRuntime(_ appState: AppState) -> DashboardRuntime? {
        guard !readsKeptDashboard, let dashboardID, dashboardID != appState.dashboardIDOnScreen,
              let runtime = appState.runtime(for: dashboardID), runtime !== appState.runtimeOnScreen else { return nil }
        return runtime
    }

    /// Runs a read on its far dashboard's runtime when it has one and the
    /// read isn't on it already.
    private func onItsRuntime<T>(_ appState: AppState, _ body: () async -> T) async -> T {
        guard let runtime = farRuntime(appState), runtime !== appState.shownRuntime else { return await body() }
        return await appState.actAcrossAwaits(onRuntime: runtime, body)
    }

    /// Where its reads go: the kept connection of the dashboard it reads, or
    /// the one on screen's (a far surface's, its own dashboard's).
    private func bridge(in appState: AppState) -> DashboardTicketBridge? {
        guard readsKeptDashboard else { return farRuntime(appState)?.dashboardTicketBridge ?? appState.dashboardTicketBridge }
        guard let dashboardID, appState.activeDashboardID != dashboardID else { return nil }
        return appState.keptDashboardRuntimes[dashboardID]?.bridge
    }

    /// Whether a read's answer is still for the dashboard it was asked of.
    private func stillCurrent(_ appState: AppState) -> Bool {
        readsKeptDashboard ? bridge(in: appState) != nil : appState.activeDashboardID == dashboardID
    }

    /// The connected Hermes' dashboard, while it is still the one this
    /// resolver was built for (a Desktop card's plugin route, #1522).
    var connectedDashboardBridge: DashboardTicketBridge? {
        guard let appState = currentAppState else { return nil }
        return bridge(in: appState)
    }

    /// Where a sent message's file may be on the host, likeliest first
    /// (`AppState.hostPaths(ofSentFile:)`), on the dashboard this reads
    /// from, which is the open chat's (`AppState.chatMediaResolver`). A
    /// room's file names its own.
    /// In a chat kept beside, `keptChat` is whose file it is.
    func hostPaths(ofSentFile path: String, keptChat: BackgroundChat? = nil) async -> [String] {
        if source == .hermes, let keptChat, let appState = currentAppState {
            return await appState.hostPaths(ofSentFile: path, keptChat: keptChat)
        }
        guard source == .hermes, let appState = currentAppState,
              dashboardID == appState.farChatDashboardID ?? appState.dashboardIDOnScreen else { return [path] }
        return await appState.hostPaths(ofSentFile: path)
    }

    /// Describe a text preview on the same host and profile as its bytes.
    func resolvedDocumentPath(for path: String) async -> String? {
        guard source == .hermes, let appState = currentAppState, let bridge = bridge(in: appState),
              bridge.dashboardID == dashboardID else { return nil }
        let visit = appState.dashboardSwitchGeneration
        let resolved = try? await AppState.resolvedWorkspaceFilePath(path, profile: profile, bridge: bridge,
                                                                     explicitProfile: true)
        guard !Task.isCancelled, visit == appState.dashboardSwitchGeneration, self.bridge(in: appState) === bridge
        else { return nil }
        return resolved
    }

    /// Grants an edit only for an original path on a workspace-capable host.
    /// Every request rechecks the captured bridge, including a large save
    /// that yields while its body is encoded.
    func documentEditor(for path: String) -> WorkspaceDocumentEditing? {
        guard source == .hermes, AppState.isAbsoluteWorkspacePath(path),
              WorkspaceDocumentPolicy.canEditOriginal(at: path),
              let root = AppState.parentWorkspacePath(path),
              let appState = currentAppState, let bridge = bridge(in: appState), bridge.dashboardID == dashboardID,
              let encoded = DashboardPath.encodedQueryComponent(path) else { return nil }
        let plugin = if let dashboardID, readsKeptDashboard || dashboardID != appState.dashboardIDOnScreen {
            appState.runtime(for: dashboardID)?.notifierPlugin
        } else {
            Optional(appState.notifierPlugin)
        }
        guard plugin?.reports(WorkspaceFilesClient.capability) == true else { return nil }

        let visit = appState.dashboardSwitchGeneration
        let isCurrent: @MainActor () -> Bool = { [weak self, weak appState] in
            guard let self, let appState else { return false }
            return visit == appState.dashboardSwitchGeneration && self.currentAppState != nil
                && self.bridge(in: appState) === bridge
        }
        let client = WorkspaceFilesClient(profile: profile, explicitProfile: true, request: { path, method, body in
            guard isCurrent() else { throw DashboardTicketBridgeError.notReady }
            return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: 45_000)
        }, sendEncoded: { path, body in
            guard isCurrent() else { throw DashboardTicketBridgeError.notReady }
            return try await bridge.requestEncodedJSON(path: path, encodedBody: body,
                                                       timeoutMilliseconds: max(45_000, body.count / 64))
        })
        let endpoint = DashboardPath.withExplicitProfile("/api/fs/read-data-url?path=\(encoded)", profile: profile)
        return WorkspaceDocumentEditing(path: path, root: root, client: client, resolvePath: { [profile] in
            guard isCurrent() else { throw DashboardTicketBridgeError.notReady }
            let resolvedPath = try await AppState.resolvedWorkspaceFilePath(path, profile: profile, bridge: bridge,
                                                                         explicitProfile: true)
            guard isCurrent() else { throw DashboardTicketBridgeError.notReady }
            return resolvedPath
        }, dataURL: { [weak appState] in
            guard let appState, isCurrent(),
                  case .dataURL(let dataURL) = await appState.dataURLRead(endpoint: endpoint, through: bridge),
                  isCurrent() else { return nil }
            return dataURL
        }, didSave: { [weak appState] in
            if isCurrent(), !self.readsKeptDashboard, appState?.activeDashboardID == self.dashboardID {
                appState?.noteWorkspaceToolCompleted("write_file")
            }
        })
    }

    /// The chat's Live Pages (`::page{id=…}`), read as its profile on its
    /// own dashboard, while that dashboard's plugin keeps pages. Every
    /// request rechecks that the bridge is still this resolver's, so a
    /// page's storage never writes to the dashboard a switch brought.
    var pagesClient: PagesClient? {
        guard source == .hermes, let appState = currentAppState, let bridge = bridge(in: appState),
              bridge.dashboardID == dashboardID else { return nil }
        let plugin = if let dashboardID, readsKeptDashboard || dashboardID != appState.dashboardIDOnScreen {
            appState.runtime(for: dashboardID)?.notifierPlugin
        } else {
            Optional(appState.notifierPlugin)
        }
        guard plugin?.reports(PagesClient.capability) == true else { return nil }
        let visit = appState.dashboardSwitchGeneration
        return PagesClient(profile: profile, request: { [weak self, weak appState] path, method, body in
            guard let self, let appState, visit == appState.dashboardSwitchGeneration,
                  self.currentAppState != nil, self.bridge(in: appState) === bridge else {
                throw DashboardTicketBridgeError.notReady
            }
            return try await bridge.requestJSON(path: path, method: method, body: body,
                                                timeoutMilliseconds: method == "GET" ? 30_000 : 20_000)
        }, exports: plugin?.reports(CardExportAccess.capability) == true)
    }

    func dataURL(for path: String) async -> String? {
        if case .dataURL(let dataURL) = await read(for: path) { return dataURL }
        return nil
    }

    /// Reads a gateway-local card image (`MEDIA:<path>` on a `media` or
    /// `composed` card) through `/api/media` with `/api/fs/read-data-url`
    /// fallback, scoped to this resolver's dashboard and profile.
    func cardImageRead(for path: String) async -> GatewayMediaRead {
        guard let appState = currentAppState else { return .failed }
        if let runtime = farRuntime(appState), runtime !== appState.shownRuntime {
            return await onItsRuntime(appState) { await cardImageRead(for: path) }
        }
        let result: GatewayMediaRead
        switch source {
        case .hermes:
            result = await appState.gatewayCardMediaRead(for: path, profile: profile, through: bridge(in: appState))
        case .roomFiles:
            result = await appState.roomFileRead(for: path)
        }
        return stillCurrent(appState) ? result : .failed
    }

    /// As `dataURL(for:)`, saying why there's none (issue 2015).
    func read(for path: String) async -> GatewayMediaRead {
        guard let appState = currentAppState else { return .failed }
        if let runtime = farRuntime(appState), runtime !== appState.shownRuntime {
            return await onItsRuntime(appState) { await read(for: path) }
        }
        let result: GatewayMediaRead
        switch source {
        case .hermes: result = await appState.gatewayMediaRead(for: path, profile: profile, through: bridge(in: appState))
        case .roomFiles: result = await appState.roomFileRead(for: path)
        }
        return stillCurrent(appState) ? result : .failed
    }

    /// The file itself on disk, for media too large for a data URL (#569).
    func file(for path: String, maxBytes: Int = DashboardFileDownloadLimits.maxBytes) async -> GatewayMediaFileResult {
        guard source == .hermes, let appState = currentAppState else { return .unavailable }
        if let runtime = farRuntime(appState), runtime !== appState.shownRuntime {
            return await onItsRuntime(appState) { await file(for: path, maxBytes: maxBytes) }
        }
        let result = await appState.gatewayMediaFile(for: path, profile: profile, maxBytes: maxBytes,
                                                     through: bridge(in: appState))
        guard stillCurrent(appState) else {
            if case .downloaded(let download) = result {
                MediaPreviewPresenter.removeDirectory(download.directory)
            }
            return .unavailable
        }
        return result
    }

    /// A video or sound on the gateway, playing as it arrives (range
    /// requests) rather than downloaded whole; nil for anything else, a
    /// room's file, or a Hermes that sends files only whole.
    func stream(for path: String) async -> AVURLAsset? {
        let kind = GatewayMediaKind(path: path)
        guard source == .hermes, kind == .video || kind == .audio, DashboardStreamLoader.playsOnPhone(path),
              let appState = currentAppState else { return nil }
        if let runtime = farRuntime(appState), runtime !== appState.shownRuntime {
            return await onItsRuntime(appState) { await stream(for: path) }
        }
        let asset = await appState.gatewayMediaStream(for: path, profile: profile, through: bridge(in: appState))
        return stillCurrent(appState) ? asset : nil
    }

    /// Opens a gateway video or sound in the player as it arrives, Share
    /// downloading it then; false when it doesn't stream (the caller
    /// downloads it as before). `stillWanted` is asked once the stream
    /// answers, before the player opens: a screen left meanwhile says no,
    /// and nothing opens over the next one.
    func openStreamed(_ path: String, title: String? = nil, stillWanted: () -> Bool = { true }) async -> Bool {
        guard let asset = await stream(for: path), !Task.isCancelled else { return false }
        guard stillWanted() else { return true }
        let name = title ?? (path as NSString).lastPathComponent
        return MediaPreviewPresenter.shared.presentStream(asset, title: name) { [self] in
            switch await self.file(for: path) {
            case .downloaded(let download): return download
            case .tooLarge: throw DashboardTicketBridgeError.oversizedResponse(limit: DashboardFileDownloadLimits.maxBytes)
            case .unavailable: throw DashboardTicketBridgeError.notReady
            }
        }
    }

    /// A picture stored inside a persisted message, for when its file is
    /// gone from the server (#652).
    func inlineImageDataURL(_ ref: InlineImageRef) async -> String? {
        guard source == .hermes, !readsKeptDashboard, let appState = currentAppState else { return nil }
        if let runtime = farRuntime(appState), runtime !== appState.shownRuntime {
            return await onItsRuntime(appState) { await inlineImageDataURL(ref) }
        }
        let result = await appState.transcriptInlineImageDataURL(ref)
        return appState.activeDashboardID == dashboardID ? result : nil
    }

    /// A sent picture: its server file, else the copy Hermes stored inside
    /// the message, since Hermes clears the files that came in through chat
    /// platforms after a day. One named from its chat's folder
    /// (`.hermes/attachments/…`) is looked for as a sent file is, once its
    /// message holds no copy (issue 5366). In a chat kept beside, `keptChat`
    /// is whose picture it is.
    func sentPictureDataURL(_ picture: Attachment, keptChat: BackgroundChat? = nil) async -> String? {
        if AppState.isAbsoluteWorkspacePath(picture.uri) {
            if let dataURL = await dataURL(for: picture.uri) { return dataURL }
            guard !Task.isCancelled, let ref = picture.inlineImage else { return nil }
            return await inlineImageDataURL(ref)
        }
        if let ref = picture.inlineImage, let dataURL = await inlineImageDataURL(ref) { return dataURL }
        guard !Task.isCancelled, AppState.namesHostFile(picture.uri) else { return nil }
        for path in await hostPaths(ofSentFile: picture.uri, keptChat: keptChat) {
            guard !Task.isCancelled else { return nil }
            if let dataURL = await dataURL(for: path) { return dataURL }
        }
        return nil
    }

    /// Where a chat picture is kept on the phone: by the server file it
    /// names, else by its place inside its message. Scoped to the connected
    /// Hermes so two servers' same-named files never mix, and a file named
    /// from a chat's folder to its message, so two chats' never do.
    func imageCacheKey(for attachment: Attachment) -> String? {
        guard currentAppState != nil else { return nil }
        let dashboard = dashboardID?.uuidString ?? ""
        if AppState.isAbsoluteWorkspacePath(attachment.uri) {
            return TranscriptImageCache.key(dashboard: dashboard, profile: profile, path: attachment.uri)
        }
        if let ref = attachment.inlineImage {
            return TranscriptImageCache.key(dashboard: dashboard, inlineImage: ref)
        }
        guard AppState.namesHostFile(attachment.uri) else { return nil }
        return TranscriptImageCache.key(dashboard: dashboard, profile: profile, path: "\(attachment.id)|\(attachment.uri)")
    }

    /// What the one player knows a clip by: its file, on this dashboard, as
    /// this profile, so two dashboards' same path are two clips
    /// (issue 5366). One path in two chats there is one file, and one clip.
    /// A file named from a chat's folder is its message's.
    func clipID(_ path: String, in message: String? = nil) -> String {
        let owner = "clip:\(dashboardID?.uuidString ?? "")|\(profile)|"
        guard let message, !AppState.isAbsoluteWorkspacePath(path) else { return owner + path }
        return owner + "\(message)|\(path)"
    }

    /// Where a reply's `MEDIA:` picture is kept on the phone, scoped like
    /// a server file attachment.
    func imageCacheKey(forMediaPath path: String) -> String? {
        guard currentAppState != nil, !path.isEmpty else { return nil }
        return TranscriptImageCache.key(dashboard: dashboardID?.uuidString ?? "", profile: profile, path: path)
    }

    /// Where a card's gateway-local image is cached on the phone, keyed by
    /// dashboard, profile, path and host modification time (ms) so in-place
    /// file rewrites on live cards always load fresh frames (hermes-conduit#4701).
    func imageCacheKey(forCardMediaPath path: String, mtime: Int64?) -> String? {
        guard currentAppState != nil, !path.isEmpty else { return nil }
        let versioned = mtime.map { "\(path)#\($0)" } ?? path
        return TranscriptImageCache.key(dashboard: dashboardID?.uuidString ?? "", profile: profile, path: versioned)
    }

    /// Scoped memory key for the last rendered frame of a `live` card, so
    /// re-showing the card swaps its image in place without flashing blank.
    /// Requires a non-empty `chat` scope so surfaces without a conversation
    /// identity (saved calls, Pulse) never cross-flash another chat's frame.
    func liveCardFrameKey(for liveName: String, chat: String? = nil) -> String? {
        guard currentAppState != nil, !liveName.isEmpty, let chat, !chat.isEmpty else { return nil }
        return "livecard|\(dashboardID?.uuidString ?? "")|\(profile)|\(chat)|\(liveName)"
    }
}

/// A gateway `MEDIA:` file fetched for opening.
enum GatewayMediaFileResult: Sendable {
    /// On disk; the receiver owns the file's directory.
    case downloaded(DashboardDownloadedFile)
    /// Larger than the phone downloads.
    case tooLarge
    /// Not fetched: an older Hermes without `/api/fs/download`, no sign-in
    /// yet, or a network failure. The data URL is the fallback.
    case unavailable
}

private struct GatewayMediaFilesKey: EnvironmentKey {
    static let defaultValue: GatewayMediaDataURLResolver? = nil
}

extension EnvironmentValues {
    /// Where Markdown's gateway file cards download videos, audio and
    /// documents from (#569). Nil keeps them on the data URL path alone.
    var gatewayMediaFiles: GatewayMediaDataURLResolver? {
        get { self[GatewayMediaFilesKey.self] }
        set { self[GatewayMediaFilesKey.self] = newValue }
    }
}
