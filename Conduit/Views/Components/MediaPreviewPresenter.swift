//
//  MediaPreviewPresenter.swift
//  Conduit
//
//  Full-screen preview for chat media (#195): agent `MEDIA:` images, video,
//  audio and documents, web images, and the user's own attachments.
//  Pictures open in the paging picture viewer (ImageGalleryViewer.swift),
//  which swipes between them and closes on a swipe down; everything else
//  opens here in Quick Look.
//
//  Presentation goes through Quick Look rather than a hand-rolled viewer:
//  QLPreviewController already gives pinch-to-zoom for images, playback for
//  video and audio, paged documents, a Done button, and the system share
//  sheet (Save Image / Save Video / Save to Files / Copy). It is presented
//  from UIKit by this singleton so transcript rows — which are Equatable-
//  gated and often inside lazy stacks — don't need presentation state of
//  their own; a row only has to hand over a local file or bytes.
//
//  Previewed bytes are written under a per-preview temporary directory that
//  keeps the original filename (the share sheet uses it as the saved name)
//  and is removed when the preview is dismissed. Files the user already had
//  on disk (local attachments) are previewed in place and never deleted.
//

import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// What an inline `MEDIA:` path points at, decided from its extension. Any
/// other file is a `.document`: it still gets a card, and opens in Quick
/// Look or, for types Quick Look must not render, the share sheet (#439).
enum GatewayMediaKind: Equatable {
    case image
    case video
    case audio
    case document

    /// Formats `UIImage` decodes inline. SVG is a document: it is active
    /// content that is shared, never rendered.
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "heif", "tiff", "tif"]
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv", "avi", "3gp"]
    static let audioExtensions: Set<String> = ["mp3", "m2a", "m4a", "wav", "aac", "ogg", "oga", "opus", "flac", "caf", "aiff", "aif"]

    /// Classifies a gateway path (optionally carrying a `?query`).
    init(path: String) {
        let withoutQuery = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? path
        let ext = (withoutQuery as NSString).pathExtension.lowercased()
        if Self.imageExtensions.contains(ext) { self = .image }
        else if Self.videoExtensions.contains(ext) { self = .video }
        else if Self.audioExtensions.contains(ext) { self = .audio }
        else { self = .document }
    }

    var systemImage: String {
        switch self {
        case .image: return "photo"
        case .video: return "play.rectangle.fill"
        case .audio: return "waveform"
        case .document: return "doc.fill"
        }
    }

    var label: String {
        switch self {
        case .image: return AppLocalization.string("Image")
        case .video: return AppLocalization.string("Video", table: .chat)
        case .audio: return AppLocalization.string("Audio")
        case .document: return AppLocalization.string("File", table: .chat)
        }
    }
}

@MainActor
final class MediaPreviewPresenter {
    /// First use sweeps staging folders left by a previous run (a preview
    /// open when the app was killed never reaches its dismiss cleanup).
    static let shared: MediaPreviewPresenter = {
        MediaPreviewPresenter.removeDirectory(MediaPreviewPresenter.stagingRoot)
        return MediaPreviewPresenter()
    }()

    /// One open preview. Each controller gets its own session (Quick Look
    /// holds its data source weakly, so `sessions` keeps it alive), which
    /// removes only its own staged directory when that controller closes.
    private final class Session: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        let url: URL
        let title: String
        /// Temporary directory created for this preview, removed on dismiss.
        let ownedDirectory: URL?
        var onFinish: (@MainActor () -> Void)?
        var didPresent = false
        /// Where the preview zooms in from and back to; see `show`.
        var transitionAnchor: UIView?
        /// The preview holds the iPhone's turning while it's up (issues
        /// 4641, 5184); `endTurning` lets it go once.
        private(set) var turnsWithPhone = false

        init(url: URL, title: String, ownedDirectory: URL?) {
            self.url = url
            self.title = title
            self.ownedDirectory = ownedDirectory
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            PreviewItem(url: url, title: title)
        }

        func previewController(_ controller: QLPreviewController, editingModeFor previewItem: QLPreviewItem) -> QLPreviewItemEditingMode {
            .disabled
        }

        /// Answering this is what gives Quick Look its swipe down to close
        /// (issue 3787): without a view to zoom back to, a video (or any
        /// file) closed only from its X, unlike a picture in Conduit's own
        /// viewer.
        func previewController(_ controller: QLPreviewController, transitionViewFor item: QLPreviewItem) -> UIView? {
            transitionAnchor
        }

        func previewControllerDidDismiss(_ controller: QLPreviewController) {
            MediaPreviewPresenter.removeDirectory(ownedDirectory)
            // Quick Look calls its delegate on the main thread.
            MainActor.assumeIsolated {
                removeTransitionAnchor()
                endTurning()
                onFinish?()
                onFinish = nil
            }
        }

        /// A video, a picture or a document turns with the phone while its
        /// preview is up, so a wide one can fill it; a sound keeps the
        /// app's portrait.
        @MainActor
        func beginTurning() {
            guard !turnsWithPhone, MediaPreviewPresenter.turnsWithPhone(url) else { return }
            turnsWithPhone = true
            InterfaceOrientationGate.allowTurning()
        }

        @MainActor
        func endTurning() {
            guard turnsWithPhone else { return }
            turnsWithPhone = false
            InterfaceOrientationGate.endLandscape()
        }

        @MainActor
        func removeTransitionAnchor() {
            transitionAnchor?.removeFromSuperview()
            transitionAnchor = nil
        }
    }

    private var sessions: [ObjectIdentifier: Session] = [:]
    /// Kept for the system's Open In menu's lifetime, and released when it
    /// closes. The menu is the app handoff for a file another reader can
    /// take (MDReader, a Markdown editor) without Conduit displaying it.
    private let openInDelegate = OpenInDelegate()
    private var savePickers: [ObjectIdentifier: SaveToFilesDelegate] = [:]

    /// Previews a file already on disk (a local attachment). The file is
    /// left in place afterwards. A type Quick Look must not render opens the
    /// share sheet instead, so it can still be saved or sent on.
    @discardableResult
    func present(fileURL: URL, title: String? = nil) -> Bool {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return false }
        guard Self.isPreviewable(filename: fileURL.lastPathComponent, mimeType: nil) else {
            return share(item: fileURL, ownedDirectory: nil)
        }
        return show(Session(url: fileURL, title: title ?? fileURL.lastPathComponent, ownedDirectory: nil))
    }

    /// Previews in-memory bytes (a download) under `filename`, so Save/Share
    /// keep the original name and type. Active web content (HTML, SVG, XML)
    /// is never handed to Quick Look's web renderer: it opens the share
    /// sheet instead. The disk write runs off the main actor; a cancelled
    /// caller presents nothing.
    @discardableResult
    func present(data: Data, filename: String, mimeType: String? = nil) async -> Bool {
        let previewable = Self.isPreviewable(filename: filename, mimeType: mimeType)
        let staged = await Task.detached(priority: .userInitiated) {
            Self.stage(data: data, filename: filename)
        }.value
        guard !Task.isCancelled else {
            Self.removeDirectory(staged?.directory)
            return false
        }
        return presentStaged(staged, previewable: previewable)
    }

    /// Previews a gateway `data:` URL, refusing active web content by its
    /// declared MIME type as well as by `filename`. Up to 16 MB of base64 is
    /// decoded and written off the main actor so a large file can't hitch
    /// the transcript on tap.
    @discardableResult
    func present(dataURL: String, filename: String) async -> Bool {
        let previewable = Self.isPreviewable(filename: filename, mimeType: Self.mimeType(ofDataURL: dataURL))
        let staged = await Task.detached(priority: .userInitiated) { () -> (directory: URL, file: URL)? in
            guard let data = DataURLLimits.decodeBase64DataURL(dataURL) else { return nil }
            return Self.stage(data: data, filename: filename)
        }.value
        return presentStaged(staged, previewable: previewable)
    }

    /// Previews a gateway file already downloaded into its own directory
    /// (#569); the directory is removed when the preview closes.
    @discardableResult
    func present(downloaded download: DashboardDownloadedFile) -> Bool {
        let previewable = Self.isPreviewable(filename: download.file.lastPathComponent, mimeType: download.mimeType)
        return presentStaged((download.directory, download.file), previewable: previewable)
    }

    /// Where downloads for preview are staged. Reached through `shared`, so
    /// the sweep of a previous run's leftovers has already happened.
    var stagingDirectory: URL { Self.stagingRoot }

    private func presentStaged(_ staged: (directory: URL, file: URL)?, previewable: Bool) -> Bool {
        guard let staged else { return false }
        guard !Task.isCancelled else {
            Self.removeDirectory(staged.directory)
            return false
        }
        guard previewable else { return share(item: staged.file, ownedDirectory: staged.directory) }
        return show(Session(url: staged.file, title: staged.file.lastPathComponent, ownedDirectory: staged.directory))
    }

    // MARK: - Presentation

    @discardableResult
    private func show(_ session: Session) -> Bool {
        guard let presenter = Self.topViewController() else {
            Self.removeDirectory(session.ownedDirectory)
            return false
        }
        let controller = QLPreviewController()
        let key = ObjectIdentifier(controller)
        session.transitionAnchor = Self.transitionAnchor(over: presenter)
        session.onFinish = { [weak self] in self?.sessions[key] = nil }
        sessions[key] = session
        controller.dataSource = session
        controller.delegate = session
        // Over, not in place of, the screens under it: a `.fullScreen`
        // preview takes the app's views out of the window, and closing it
        // puts them back, which re-laid out every live tab. Under the
        // Artifacts page that re-layout of the Chats list never settled and
        // the watchdog killed the app.
        controller.modalPresentationStyle = .overFullScreen
        // As `.fullScreen` did: Quick Look's chrome sets the status bar.
        controller.modalPresentationCapturesStatusBarAppearance = true
        // The rows under it stay on screen, so their `onDisappear` no longer
        // stops an inline clip: Quick Look has its own player.
        ChatAudioClipPlayer.shared.stop()
        presenter.present(controller, animated: true) {
            session.didPresent = true
            // Only a preview that showed turns: a refused one holds nothing.
            session.beginTurning()
        }
        // UIKit refuses (and only logs) a presentation while another is in
        // flight, and then never calls the completion or the dismiss
        // delegate. Reclaim such a session once the transition has had
        // ample time to finish.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !session.didPresent, controller.presentingViewController == nil else { return }
            session.removeTransitionAnchor()
            session.endTurning()
            self?.sessions[key] = nil
            Self.removeDirectory(session.ownedDirectory)
        }
        return true
    }

    /// An invisible point in the middle of the screen for Quick Look to zoom
    /// from and back to: the presenter is a singleton and doesn't know the
    /// row that was tapped. Quick Look offers its swipe down only with one
    /// (issue 3787); a view that isn't on screen shows a white frame as it
    /// closes, so this one is put in the window.
    private static func transitionAnchor(over presenter: UIViewController) -> UIView? {
        guard let host = presenter.view.window ?? presenter.view else { return nil }
        let anchor = UIView(frame: CGRect(x: host.bounds.midX - 1, y: host.bounds.midY - 1, width: 2, height: 2))
        anchor.backgroundColor = .clear
        anchor.isUserInteractionEnabled = false
        anchor.isAccessibilityElement = false
        anchor.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        host.addSubview(anchor)
        return anchor
    }

    private var galleries: [ObjectIdentifier: ImageGalleryViewController] = [:]

    /// Opens pictures in the paging viewer at `index`; each one's original
    /// is fetched as its page comes near. `placeholder` shows on the first
    /// page until its original is in.
    @discardableResult
    func presentGallery(_ items: [ImageGalleryItem], startingAt index: Int, placeholder: UIImage? = nil,
                        showsGrid: Bool = false) -> Bool {
        guard !items.isEmpty, let presenter = Self.topViewController() else { return false }
        let controller = ImageGalleryViewController(items: items, startingAt: index, placeholder: placeholder,
                                                    opensOnGrid: showsGrid && ImageGallery.showsStrip(count: items.count))
        let key = ObjectIdentifier(controller)
        controller.onFinish = { [weak self] in self?.galleries[key] = nil }
        galleries[key] = controller
        // Over the screens under it, as Quick Look is (see `show`).
        controller.modalPresentationStyle = .overFullScreen
        controller.modalTransitionStyle = .crossDissolve
        controller.modalPresentationCapturesStatusBarAppearance = true
        ChatAudioClipPlayer.shared.stop()
        presenter.present(controller, animated: true)
        // As in `show`: a presentation refused while another is in flight
        // never completes, so its fetched copies are reclaimed. One that
        // showed and closed by then has finished already; this is a no-op.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard controller.presentingViewController == nil else { return }
            controller.finish()
        }
        return true
    }

    /// The system share sheet for a file Quick Look must not render (HTML,
    /// SVG, XML), so it can still be saved to Files or sent to another app
    /// without Conduit displaying it, or for a menu's Share item. A staged
    /// copy is removed once the sheet closes. False only when there is no
    /// screen to present from.
    ///
    /// A refusal can't be told apart at once: UIActivityViewController
    /// presents late on iOS 27 (UIKit holds it until its service is up), so
    /// it isn't linked to its presenter yet when `present` returns, and a
    /// refused one never calls its completion either. So a refused sheet is
    /// only reclaimed, later, like a refused Quick Look (`show`).
    private func share(item: URL, ownedDirectory: URL?) -> Bool {
        guard let presenter = Self.topViewController() else {
            Self.removeDirectory(ownedDirectory)
            return false
        }
        let controller = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            Self.removeDirectory(ownedDirectory)
        }
        if let popover = controller.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        let presentation = SharePresentation()
        presenter.present(controller, animated: true) { presentation.didPresent = true }
        // A presentation refused while another is in flight never calls
        // either completion, so reclaim the staged copy. A cold share sheet
        // took about 4 s to come up on the iOS 27 simulator, hence the wait
        // and the check that it never presented; one already closed by then
        // has removed the copy itself, and removing again is a no-op.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(15))
            guard !presentation.didPresent, controller.presentingViewController == nil else { return }
            Self.removeDirectory(ownedDirectory)
        }
        return true
    }

    /// The system share sheet for a staged file that has no Open In app,
    /// or when the Open In menu can't present. The caller keeps the file.
    ///
    /// A Share item in a SwiftUI `Menu` or context menu comes here rather
    /// than being a `ShareLink`: on iPad a `ShareLink` anchors its popover
    /// to the menu item, which is gone once the menu closes, so no sheet
    /// shows (issue 2701). This one anchors to the screen under the menu.
    @discardableResult
    func presentShare(fileURL: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return false }
        return share(item: fileURL, ownedDirectory: nil)
    }

    /// The system share sheet for a file staged for it (`stage(data:filename:)`),
    /// whose `directory` is removed once the sheet closes: a chat's export
    /// (Export Chat…).
    @discardableResult
    func presentShare(stagedFile fileURL: URL, in directory: URL) -> Bool {
        share(item: fileURL, ownedDirectory: directory)
    }

    /// The system share sheet for a link (an artifact that is a web page or
    /// a hosted picture), for a menu's Share item as `presentShare(fileURL:)`.
    @discardableResult
    func presentShare(link: URL) -> Bool {
        share(item: link, ownedDirectory: nil)
    }

    // MARK: - Save to Files

    /// The system Files picker, saving a copy of the file where the user
    /// picks (issue 1809): a direct Save to Files beside Open and Share.
    /// `ownedDirectory`, a copy staged for it, is removed once the picker
    /// closes, saved or cancelled; nil leaves the file to its caller. False
    /// when the file is gone or there is no screen to present from.
    @discardableResult
    func presentSaveToFiles(fileURL: URL, ownedDirectory: URL? = nil) -> Bool {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let presenter = Self.topViewController() else {
            Self.removeDirectory(ownedDirectory)
            return false
        }
        let picker = UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
        let key = ObjectIdentifier(picker)
        // UIKit holds the delegate weakly: keep it until the picker closes.
        let delegate = SaveToFilesDelegate { [weak self] in
            Self.removeDirectory(ownedDirectory)
            self?.savePickers[key] = nil
        }
        savePickers[key] = delegate
        picker.delegate = delegate
        presenter.present(picker, animated: true)
        // As in `share`: a refused picker never calls its delegate, so its
        // copy is reclaimed once it never presented.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard picker.presentingViewController == nil, self?.savePickers[key] != nil else { return }
            delegate.finish()
        }
        return true
    }

    /// Save to Files for a file someone else owns (the Markdown reader's
    /// staged copy): the picker gets a copy of its own, so the owner
    /// removing its file (the reader leaving the screen under a full-screen
    /// picker) can't take the file away before it is saved.
    /// The copy is made off the main actor, as the other staging is: the
    /// reader's file can be up to 16 MB.
    func presentSaveToFiles(copyOf fileURL: URL) async -> Bool {
        let staged = await Task.detached(priority: .userInitiated) { () -> (directory: URL, file: URL)? in
            guard let data = try? Data(contentsOf: fileURL) else { return nil }
            return Self.stage(data: data, filename: fileURL.lastPathComponent)
        }.value
        guard let staged else { return false }
        guard !Task.isCancelled else {
            Self.removeDirectory(staged.directory)
            return false
        }
        return presentSaveToFiles(fileURL: staged.file, ownedDirectory: staged.directory)
    }

    /// Save to Files for a gateway file already downloaded into its own
    /// directory, which goes when the picker closes.
    @discardableResult
    func presentSaveToFiles(downloaded download: DashboardDownloadedFile) -> Bool {
        guard !Task.isCancelled else {
            Self.removeDirectory(download.directory)
            return false
        }
        return presentSaveToFiles(fileURL: download.file, ownedDirectory: download.directory)
    }

    /// Save to Files for a gateway `data:` URL, decoded and staged off the
    /// main actor under `filename`. Active web content is only saved, never
    /// rendered, so it needs no policy here.
    @discardableResult
    func presentSaveToFiles(dataURL: String, filename: String) async -> Bool {
        let staged = await Task.detached(priority: .userInitiated) { () -> (directory: URL, file: URL)? in
            guard let data = DataURLLimits.decodeBase64DataURL(dataURL) else { return nil }
            return Self.stage(data: data, filename: filename)
        }.value
        guard let staged else { return false }
        guard !Task.isCancelled else {
            Self.removeDirectory(staged.directory)
            return false
        }
        return presentSaveToFiles(fileURL: staged.file, ownedDirectory: staged.directory)
    }

    /// The system's Open In menu for a file another app can read (MDReader,
    /// a Markdown editor), so the reader the user already trusts opens it
    /// without a Files-app detour. The staged file belongs to the caller.
    @discardableResult
    func presentOpenIn(fileURL: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return false }
        // A menu still up (or coming up) keeps its controller: a second tap
        // must not drop the only reference to the one on screen.
        guard openInDelegate.controller == nil else { return true }
        guard let presenter = Self.topViewController() else { return false }
        let controller = UIDocumentInteractionController(url: fileURL)
        controller.delegate = openInDelegate
        openInDelegate.controller = controller
        let source = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY,
                            width: 0, height: 0)
        let presented = controller.presentOpenInMenu(from: source, in: presenter.view, animated: true)
        if !presented { openInDelegate.controller = nil }
        return presented
    }

    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    // MARK: - Content policy

    nonisolated static let blockedExtensions: Set<String> = [
        "html", "htm", "xhtml", "xht", "svg", "svgz", "xml", "webarchive", "mht", "mhtml"
    ]
    nonisolated static let blockedMIMETypes: Set<String> = [
        "text/html", "application/xhtml+xml", "image/svg+xml", "text/xml",
        "application/xml", "application/x-webarchive", "multipart/related"
    ]

    /// Whether a preview turns with an iPhone: everything with something to
    /// see (videos issue 4641, pictures and documents issue 5184), so all
    /// but a sound, told by its extension, as a chat's card names it, or by
    /// its type for a sound format the card doesn't list.
    nonisolated static func turnsWithPhone(_ url: URL) -> Bool {
        switch GatewayMediaKind(path: url.lastPathComponent) {
        case .audio: return false
        case .image, .video: return true
        case .document: return UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) != true
        }
    }

    /// False for content Quick Look would render as a web page.
    nonisolated static func isPreviewable(filename: String, mimeType: String?) -> Bool {
        let ext = (sanitizedFilename(filename) as NSString).pathExtension.lowercased()
        if blockedExtensions.contains(ext) { return false }
        if let mimeType {
            let base = mimeType.split(separator: ";", maxSplits: 1).first.map(String.init) ?? mimeType
            if blockedMIMETypes.contains(base.trimmingCharacters(in: .whitespaces).lowercased()) { return false }
        }
        return true
    }

    /// The MIME type in a `data:<type>;base64,` header, lowercased.
    nonisolated static func mimeType(ofDataURL value: String) -> String? {
        guard value.lowercased().hasPrefix("data:") else { return nil }
        let header = value.dropFirst(5).prefix { $0 != ";" && $0 != "," }
        let type = header.trimmingCharacters(in: .whitespaces).lowercased()
        return type.isEmpty ? nil : type
    }

    // MARK: - Download

    nonisolated static func boundedDownload(_ url: URL, limit: Int = DataURLLimits.maxDecodedBytes) async -> (Data, URLResponse)? {
        guard case .downloaded(let data, let response) = await boundedDownloadResult(url, limit: limit) else { return nil }
        return (data, response)
    }

    /// `boundedDownload`, telling a body over `limit` apart from a failed
    /// fetch.
    nonisolated static func boundedDownloadResult(_ url: URL, limit: Int = DataURLLimits.maxDecodedBytes) async -> BoundedDownloadResult {
        do {
            // A link on a dashboard behind a client-certificate proxy passes it too.
            let (bytes, response) = try await URLSession.dashboardShared.bytes(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return .failed }
            if response.expectedContentLength > Int64(limit) { return .tooLarge }
            var data = Data()
            if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
            // Gather into a fixed chunk and append in bulk: appending each
            // byte to `Data` costs millions of calls for a large image.
            let chunkSize = 64 * 1024
            var chunk = [UInt8]()
            chunk.reserveCapacity(chunkSize)
            for try await byte in bytes {
                chunk.append(byte)
                if chunk.count == chunkSize {
                    data.append(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                    if data.count > limit { return .tooLarge }
                }
            }
            data.append(contentsOf: chunk)
            guard data.count <= limit else { return .tooLarge }
            return data.isEmpty ? .failed : .downloaded(data, response)
        } catch {
            return .failed
        }
    }

    // MARK: - Staging

    nonisolated static let stagingRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("Conduit-Media-Preview", isDirectory: true)

    /// Writes `text` to `<tmp>/Conduit-Media-Preview/<uuid>/<filename>`.
    nonisolated static func stage(text: String, filename: String) -> (directory: URL, file: URL)? {
        guard let data = text.data(using: .utf8) else { return nil }
        return stage(data: data, filename: filename)
    }

    /// Writes `data` to `<tmp>/Conduit-Media-Preview/<uuid>/<filename>`.
    nonisolated static func stage(data: Data, filename: String) -> (directory: URL, file: URL)? {
        let directory = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = directory.appendingPathComponent(sanitizedFilename(filename))
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return (directory, file)
        } catch {
            removeDirectory(directory)
            return nil
        }
    }

    /// Keeps the last path component of a gateway path or URL, stripped of
    /// separators and a query, so it is always a single safe file name.
    nonisolated static func sanitizedFilename(_ raw: String) -> String {
        let withoutQuery = raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
        let last = withoutQuery.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let cleaned = last
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return "media" }
        return truncatedFilename(cleaned)
    }

    /// File systems cap a name at 255 bytes; keep the extension and trim the
    /// stem so an over-long gateway name still stages.
    nonisolated static func truncatedFilename(_ name: String, maxBytes: Int = 200) -> String {
        guard name.utf8.count > maxBytes else { return name }
        let ext = (name as NSString).pathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 16 ? "" : ".\(ext)"
        var stem = suffix.isEmpty ? name : String(name.dropLast(suffix.count))
        while stem.utf8.count + suffix.utf8.count > maxBytes, !stem.isEmpty {
            stem.removeLast()
        }
        return stem.isEmpty ? "media\(suffix)" : stem + suffix
    }

    nonisolated static func filename(for url: URL, response: URLResponse?, fallback: String) -> String {
        let candidate = response?.suggestedFilename ?? url.lastPathComponent
        var name = sanitizedFilename(candidate.isEmpty ? fallback : candidate)
        if (name as NSString).pathExtension.isEmpty,
           let mime = response?.mimeType,
           let ext = UTType(mimeType: mime)?.preferredFilenameExtension {
            name += ".\(ext)"
        }
        return name
    }

    nonisolated static func removeDirectory(_ directory: URL?) {
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Whether a share sheet's presentation finished, read when deciding
/// whether UIKit refused it.
@MainActor
private final class SharePresentation {
    var didPresent = false
}

/// Hears a Save to Files picker close, saved or cancelled, once.
@MainActor
private final class SaveToFilesDelegate: NSObject, UIDocumentPickerDelegate {
    private var onFinish: (() -> Void)?

    init(onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
    }

    func finish() {
        onFinish?()
        onFinish = nil
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finish()
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish()
    }
}

/// Retains the Open In controller until the system menu closes: UIKit
/// holds its delegate weakly.
private final class OpenInDelegate: NSObject, UIDocumentInteractionControllerDelegate {
    var controller: UIDocumentInteractionController?

    func documentInteractionControllerDidDismissOpenInMenu(_ controller: UIDocumentInteractionController) {
        release(controller)
    }

    func documentInteractionController(_ controller: UIDocumentInteractionController,
                                       didEndSendingToApplication bundleIdentifier: String?) {
        release(controller)
    }

    /// Only the controller that closed lets go of its slot.
    private func release(_ closed: UIDocumentInteractionController) {
        if controller === closed { controller = nil }
    }
}

private final class PreviewItem: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL?, title: String?) {
        previewItemURL = url
        previewItemTitle = title
    }
}

/// Makes an inline media view open the full-screen preview on tap, and
/// tells VoiceOver it is a button that does so.
struct MediaPreviewTapModifier: ViewModifier {
    let action: () -> Void
    /// In place of the opening hint, when a tap does something else (a
    /// file that couldn't be read tries again).
    var hint: Text? = nil

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(hint ?? Text("Opens full screen with save and share"))
    }
}

extension View {
    func opensMediaPreview(_ action: @escaping () -> Void, hint: Text? = nil) -> some View {
        modifier(MediaPreviewTapModifier(action: action, hint: hint))
    }
}

/// A streamed download against a size ceiling.
enum BoundedDownloadResult {
    case downloaded(Data, URLResponse)
    /// The body was larger than the ceiling: abandoned, not buffered whole.
    case tooLarge
    /// Not a 2xx answer, no body, or the fetch failed.
    case failed
}
