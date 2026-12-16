//
//  StreamedMediaPlayer.swift
//  Conduit
//
//  A dashboard video or sound opened from a chat, Artifacts, Files or a
//  task plays as it arrives (DashboardStream.swift) in the system player,
//  instead of downloading whole into Quick Look first (Eric, 2026-12-16).
//  Share downloads the file then, as Quick Look's Share had it on disk.
//

import AVKit
import UIKit

extension MediaPreviewPresenter {
    /// Plays `asset` full screen, from the start. `download` fetches the
    /// whole file for Share; nil leaves Share out. False when there's no
    /// screen to present from.
    @discardableResult
    func presentStream(_ asset: AVURLAsset, title: String,
                       download: (@MainActor () async throws -> DashboardDownloadedFile)?) -> Bool {
        guard !Task.isCancelled, let presenter = Self.topViewController() else { return false }
        // A clip playing inline in a row would talk over this one.
        ChatAudioClipPlayer.shared.stop()
        RichAudioPlayer.shared.stop(endingSession: false)
        let controller = StreamedMediaController(asset: asset, title: title, download: download)
        presenter.present(controller, animated: true)
        return true
    }
}

/// The system player in a bar of its own (Done, Share), holding the audio
/// while it plays and the iPhone's turning while a video is up (issue 4641).
final class StreamedMediaController: UINavigationController {
    private let player: AVPlayer
    private let playerController = AVPlayerViewController()
    private let download: (@MainActor () async throws -> DashboardDownloadedFile)?
    private let turns: Bool
    private var turning = false
    private var statusWatch: NSKeyValueObservation?
    private var failureWatch: NSKeyValueObservation?
    private nonisolated(unsafe) var interruption: NSObjectProtocol?
    private var sharing: Task<Void, Never>?
    private var fellBack = false
    private var recovering: Task<Void, Never>?

    init(asset: AVURLAsset, title: String, download: (@MainActor () async throws -> DashboardDownloadedFile)?) {
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        self.download = download
        // the file's own name (the asset's), not a title that may have lost its extension
        turns = GatewayMediaKind(path: asset.url.lastPathComponent) != .audio
        super.init(nibName: nil, bundle: nil)
        playerController.player = player
        playerController.title = title
        playerController.navigationItem.leftBarButtonItem = UIBarButtonItem(
            systemItem: .done,
            primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) }
        )
        if download != nil {
            let share = UIBarButtonItem(
                image: UIImage(systemName: "square.and.arrow.up"),
                primaryAction: UIAction { [weak self] _ in self?.share() }
            )
            share.accessibilityLabel = AppLocalization.string("Share")
            playerController.navigationItem.rightBarButtonItem = share
        }
        viewControllers = [playerController]
        // Over, not in place of, the screens under it, as Quick Look is
        // (MediaPreviewPresenter.show): a `.fullScreen` one takes the app's
        // views out of the window, and their re-layout on closing once got
        // the app killed under Artifacts.
        modalPresentationStyle = .overFullScreen
        modalPresentationCapturesStatusBarAppearance = true
        navigationBar.barStyle = .black
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        // one UIKit never showed never disappears either
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // The lease follows playback: playing takes it, a pause, the end or a
        // failed load hands the audio back while the player stays up.
        statusWatch = player.observe(\.timeControlStatus, options: [.new]) { player, _ in
            let status = player.timeControlStatus
            Task { @MainActor in
                switch status {
                case .playing: RichAudioPlayer.preparePlayback()
                case .paused: RichAudioPlayer.endPlayback()
                default: break
                }
            }
        }
        failureWatch = player.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in
                RichAudioPlayer.endPlayback()
                self?.playbackFailed()
            }
        }
        // A call or Siri taking the audio pauses it and lets the lease go.
        interruption = NotificationCenter.default.addObserver(
            forName: .audioSessionInterruption, object: nil, queue: .main
        ) { [weak self] note in
            guard AudioSessionInterruption(note) == .began else { return }
            MainActor.assumeIsolated {
                self?.player.pause()
                RichAudioPlayer.endPlayback()
            }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        beginTurning()
        if player.timeControlStatus == .paused, player.currentTime() == .zero {
            RichAudioPlayer.preparePlayback()
            player.play()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Share's sheet over the player isn't the player going away.
        guard isBeingDismissed || presentingViewController == nil else { return }
        sharing?.cancel()
        recovering?.cancel()
        player.pause()
        RichAudioPlayer.endPlayback()
        endTurning()
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        interruption = nil
        statusWatch = nil
        failureWatch = nil
    }

    /// A video turns with the phone while it's up (one hold, however often
    /// it appears); a sound stays in portrait.
    func beginTurning() {
        guard turns, !turning else { return }
        turning = true
        InterfaceOrientationGate.allowTurning()
    }

    /// Gives back the hold `beginTurning` took, once.
    func endTurning() {
        guard turning else { return }
        turning = false
        InterfaceOrientationGate.endLandscape()
    }

    /// Downloads the whole file, then offers it to the share sheet, which
    /// removes the copy when it closes. A spinner stands in for Share while
    /// it downloads, and a download that fails says why.
    private func share() {
        guard sharing == nil, let download else { return }
        let button = playerController.navigationItem.rightBarButtonItem
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        let waiting = UIBarButtonItem(customView: spinner)
        waiting.accessibilityLabel = AppLocalization.string("Share")
        playerController.navigationItem.rightBarButtonItem = waiting
        sharing = Task { @MainActor [weak self] in
            defer {
                self?.playerController.navigationItem.rightBarButtonItem = button
                self?.sharing = nil
            }
            let file: DashboardDownloadedFile
            do {
                file = try await download()
            } catch DashboardTicketBridgeError.oversizedResponse {
                self?.said(AppLocalization.string("Too large to open on this phone"))
                return
            } catch {
                if !Task.isCancelled { self?.said(AppLocalization.string("Couldn’t reach your Hermes. Try again.")) }
                return
            }
            guard !Task.isCancelled, self?.presentingViewController != nil else {
                MediaPreviewPresenter.removeDirectory(file.directory)
                return
            }
            if !MediaPreviewPresenter.shared.presentShare(stagedFile: file.file, in: file.directory) {
                self?.said(AppLocalization.string("Couldn't open the share sheet. Try again."))
            }
        }
    }

    /// The stream stopped (the probe answered, a later stretch didn't):
    /// the file downloads whole and opens in Quick Look, as it did before
    /// streaming, once; with no download, the player shows its own failure.
    private func playbackFailed() {
        guard let download, !fellBack else { return }
        fellBack = true
        // its own download, so a Share under way neither blocks it nor is cut short
        recovering = Task { @MainActor [weak self] in
            defer { self?.recovering = nil }
            do {
                let file = try await download()
                // a share sheet up over the player closes first
                while !Task.isCancelled, self?.presentedViewController != nil {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                guard let self, !Task.isCancelled, self.presentingViewController != nil else {
                    MediaPreviewPresenter.removeDirectory(file.directory)
                    return
                }
                self.dismiss(animated: true) {
                    // it removes the copy itself when it can't show it
                    _ = MediaPreviewPresenter.shared.present(downloaded: file)
                }
            } catch DashboardTicketBridgeError.oversizedResponse {
                self?.said(AppLocalization.string("Too large to open on this phone"))
            } catch {
                if !Task.isCancelled { self?.said(AppLocalization.string("Couldn’t reach your Hermes. Try again.")) }
            }
        }
    }

    private func said(_ message: String) {
        guard presentingViewController != nil, presentedViewController == nil else { return }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: AppLocalization.string("OK"), style: .default))
        present(alert, animated: true)
    }
}
