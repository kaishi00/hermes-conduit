//
//  ImageGalleryViewer.swift
//  Conduit
//
//  The full-screen picture viewer: a chat's pictures, an Artifacts list's or
//  a folder's, paged left and right, closed with a swipe down. Pinch and a
//  double tap zoom; a zoomed picture pans, and its edge hands the swipe on
//  to the next one. Share offers Save Image, Copy and Save to Files, as
//  Quick Look did, and Save to Hermes Album (PhonePhotoAlbum). Videos, audio and documents still open in Quick Look
//  (MediaPreviewPresenter); only pictures page here.
//
//  A gallery is a list of items, each fetching its own original when its
//  page needs it: the tapped one first, then its neighbours. Nothing is
//  fetched for a picture the reader never swipes near. Copies fetched for
//  the viewer are removed when it closes.
//

import ImageIO
import SwiftUI
import UIKit

/// One picture a gallery can show.
struct ImageGalleryItem: Identifiable {
    /// Which picture it is (`ImageGalleryItem.mediaID(path:)` and the
    /// like), so the one tapped is found in its list.
    let id: String
    /// The name it is shared and saved under, shown above it.
    let title: String
    /// A small copy for the viewer's strip and grid (desktop issue 1161),
    /// from what the phone holds already: never a fetch. Nil, or nil
    /// returned, shows a symbol until the viewer has the original.
    let thumbnail: (@MainActor () async -> UIImage?)?
    /// Fetches the original to a file.
    let load: @MainActor () async -> ImageGalleryLoad

    init(id: String, title: String, thumbnail: (@MainActor () async -> UIImage?)? = nil,
         load: @escaping @MainActor () async -> ImageGalleryLoad) {
        self.id = id
        self.title = title
        self.thumbnail = thumbnail
        self.load = load
    }

    static func mediaID(path: String) -> String { "path:\(path)" }
    static func webID(_ url: String) -> String { "web:\(url)" }
    static func attachmentID(_ attachment: Attachment) -> String {
        if attachment.uri.hasPrefix("/") { return mediaID(path: attachment.uri) }
        if let ref = attachment.inlineImage {
            return "inline:\(ref.sessionId)|\(ref.rowId)|\(ref.index)"
        }
        return "attachment:\(attachment.uri)"
    }
}

/// What fetching a picture's original came to.
enum ImageGalleryLoad: Sendable {
    case file(ImageGalleryFile)
    /// Larger than the phone downloads.
    case tooLarge
    case unavailable

    init(_ file: ImageGalleryFile?) {
        self = file.map(ImageGalleryLoad.file) ?? .unavailable
    }

    var file: ImageGalleryFile? {
        if case .file(let file) = self { return file }
        return nil
    }
}

/// A picture's original on disk.
struct ImageGalleryFile: Sendable {
    let url: URL
    /// A copy fetched for the viewer, removed when it closes. Nil for a file
    /// that stays (a local photo, or one kept on the phone).
    let ownedDirectory: URL?

    init(url: URL, ownedDirectory: URL?) {
        self.url = url
        self.ownedDirectory = ownedDirectory
    }

    init(_ download: DashboardDownloadedFile) {
        self.init(url: download.file, ownedDirectory: download.directory)
    }

    /// A gateway `data:` URL written to its own staging folder, decoded and
    /// written off the main actor.
    static func staged(dataURL: String, filename: String) async -> ImageGalleryFile? {
        await Task.detached(priority: .userInitiated) { () -> ImageGalleryFile? in
            guard let data = DataURLLimits.decodeBase64DataURL(dataURL),
                  let staged = MediaPreviewPresenter.stage(data: data, filename: filename) else { return nil }
            return ImageGalleryFile(url: staged.file, ownedDirectory: staged.directory)
        }.value
    }

    /// Bytes written to their own staging folder off the main actor.
    static func staged(data: Data, filename: String) async -> ImageGalleryFile? {
        await Task.detached(priority: .userInitiated) { () -> ImageGalleryFile? in
            guard let staged = MediaPreviewPresenter.stage(data: data, filename: filename) else { return nil }
            return ImageGalleryFile(url: staged.file, ownedDirectory: staged.directory)
        }.value
    }
}

/// The pictures around the one tapped: a chat's, a list's or a folder's.
/// Screens set it in the environment; a picture asks it for its neighbours
/// only when tapped, so building the list costs nothing while scrolling.
@MainActor
final class ImageGallerySource {
    private var makeItems: @MainActor () -> [ImageGalleryItem]

    init(_ makeItems: @escaping @MainActor () -> [ImageGalleryItem] = { [] }) {
        self.makeItems = makeItems
    }

    /// A screen holding its source as state points it at what it shows
    /// now. The source keeps its identity, so the pictures reading it from
    /// the environment never redraw for it.
    func update(_ makeItems: @escaping @MainActor () -> [ImageGalleryItem]) {
        self.makeItems = makeItems
    }

    func items() -> [ImageGalleryItem] { makeItems() }
}

private struct ImageGallerySourceKey: EnvironmentKey {
    static let defaultValue: ImageGallerySource? = nil
}

extension EnvironmentValues {
    /// The pictures a tapped picture pages through. Nil opens it alone.
    var imageGallery: ImageGallerySource? {
        get { self[ImageGallerySourceKey.self] }
        set { self[ImageGallerySourceKey.self] = newValue }
    }
}

enum ImageGallery {
    /// Where `item` sits in `items`, which holds each picture once (the
    /// first time it shows): `item` alone when the list doesn't have it.
    static func placing(_ item: ImageGalleryItem, in items: [ImageGalleryItem]) -> (items: [ImageGalleryItem], index: Int) {
        var unique = deduplicated(items)
        guard let index = unique.firstIndex(where: { $0.id == item.id }) else { return ([item], 0) }
        // The tapped one fetches the way its row does.
        unique[index] = item
        return (unique, index)
    }

    static func deduplicated(_ items: [ImageGalleryItem]) -> [ImageGalleryItem] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    /// Opens `item` among `source`'s pictures, showing `placeholder` (the
    /// row's own copy) until the original is in. `showsGrid` (a mosaic's
    /// "+N") opens on the grid of every picture, `item` ringed in it.
    @MainActor
    @discardableResult
    static func open(_ item: ImageGalleryItem, in source: ImageGallerySource?, placeholder: UIImage? = nil,
                     showsGrid: Bool = false) -> Bool {
        let placed = placing(item, in: source?.items() ?? [])
        return MediaPreviewPresenter.shared.presentGallery(placed.items, startingAt: placed.index, placeholder: placeholder,
                                                           showsGrid: showsGrid)
    }

    /// Whether the viewer shows its strip of pictures and its grid button:
    /// only when it pages through more than one.
    static func showsStrip(count: Int) -> Bool { count > 1 }

    /// What closing the grid does: back to the picture under it, or, when
    /// the viewer opened on the grid (a "+N"), the viewer closes too.
    static func closingGridClosesViewer(openedOnGrid: Bool) -> Bool { openedOnGrid }

    /// The step a finished drag ends in: whether it closes the viewer.
    /// Past a fifth of the screen, or flung, it closes; back towards the
    /// middle, it doesn't.
    static func dragCloses(translation: CGFloat, velocity: CGFloat, height: CGFloat) -> Bool {
        let distance = abs(translation)
        guard distance > 12 else { return false }
        let onward = velocity == 0 || (velocity > 0) == (translation > 0)
        if abs(velocity) > 900 { return onward }
        return distance > max(100, height * 0.2) && (onward || abs(velocity) < 200)
    }

    /// How faded the backdrop is as a picture is dragged `translation` away.
    static func backdropAlpha(translation: CGFloat, height: CGFloat) -> CGFloat {
        guard height > 0 else { return 1 }
        return max(0.25, 1 - abs(translation) / (height * 0.6))
    }

    /// Whether a page that failed is fetched again when paged to: after a
    /// failure (a dropped connection), yes; when it was too large, no, since
    /// it would be again. `tooLarge` is nil for a page that hasn't failed.
    static func fetchesAgain(afterFailure tooLarge: Bool?) -> Bool {
        tooLarge == false
    }

    /// The pages a viewer at `index` fetches: its own, then its neighbours.
    static func prefetchOrder(around index: Int, count: Int) -> [Int] {
        [index, index + 1, index - 1].filter { $0 >= 0 && $0 < count }
    }
}

// MARK: - Viewer

@MainActor
final class ImageGalleryViewController: UIViewController {
    private let items: [ImageGalleryItem]
    private var index: Int
    private let placeholder: UIImage?
    /// The page the row's copy belongs to.
    private let placeholderIndex: Int
    /// Pictures decoded already, so a page the pager makes again (a swipe
    /// away and back) shows its picture without decoding it again.
    private let decoded: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()
    private let pager = UIPageViewController(
        transitionStyle: .scroll,
        navigationOrientation: .horizontal,
        options: [.interPageSpacing: 16]
    )
    private let backdrop = UIView()
    private let topBar = ImageGalleryBarView()
    private let topShade = CAGradientLayer()
    private let doneButton = UIButton(type: .system)
    private let shareButton = UIButton(type: .system)
    /// Opens the grid of every picture (desktop issue 1161).
    private let gridButton = UIButton(type: .system)
    private let titleLabel = UILabel()
    private let counterLabel = UILabel()
    private lazy var dismissPan = UIPanGestureRecognizer(target: self, action: #selector(dismissPanned(_:)))

    private var files: [Int: ImageGalleryFile] = [:]
    private var loads: [Int: Task<ImageGalleryLoad, Never>] = [:]
    /// Pages whose original couldn't be had, and whether it was too large.
    private var failed: [Int: Bool] = [:]
    /// Every page made, including the pager's neighbours ready offscreen,
    /// so a picture arriving reaches the page about to show it.
    private let pages = NSHashTable<ImageGalleryPageController>.weakObjects()
    private var closed = false
    private var chromeHidden = false
    /// The pictures small along the bottom, the one shown ringed; a tap
    /// shows it (desktop issue 1161). Only for more than one picture.
    private lazy var strip = ImageGalleryThumbnails.strip()
    /// Whether this viewer has a strip; asking `strip` itself would make one.
    private var hasStrip: Bool { ImageGallery.showsStrip(count: items.count) }
    private let bottomShade = CAGradientLayer()
    private let bottomShadeView = UIView()
    /// The grid of every picture over the viewer, while it shows.
    private var grid: ImageGalleryGridController?
    /// The viewer opened on the grid (a mosaic's "+N"): closing the grid
    /// closes it.
    private let opensOnGrid: Bool
    /// Small copies for the strip and the grid, made from what the phone
    /// holds, never fetched.
    private lazy var thumbnails = ImageGalleryThumbnails(items: items) { [weak self] index in
        self?.files[index]?.url
    }
    /// Called once the viewer has closed (or was never shown).
    var onFinish: (() -> Void)?

    init(items: [ImageGalleryItem], startingAt index: Int, placeholder: UIImage?, opensOnGrid: Bool = false) {
        self.items = items
        self.index = min(max(index, 0), max(items.count - 1, 0))
        self.placeholder = placeholder
        self.placeholderIndex = self.index
        self.opensOnGrid = opensOnGrid
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var prefersStatusBarHidden: Bool { chromeHidden }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var prefersHomeIndicatorAutoHidden: Bool { chromeHidden }
    override var canBecomeFirstResponder: Bool { true }

    override func loadView() {
        let root = ImageGalleryRootView()
        root.onEscape = { [weak self] in self?.escape() }
        root.onPage = { [weak self] step in
            guard let self, self.grid == nil, self.items.indices.contains(self.index + step) else { return false }
            self.go(by: step)
            return true
        }
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .clear
        backdrop.backgroundColor = .black
        backdrop.frame = view.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdrop)

        addChild(pager)
        pager.view.frame = view.bounds
        pager.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        pager.view.backgroundColor = .clear
        view.addSubview(pager.view)
        pager.didMove(toParent: self)
        pager.dataSource = self
        pager.delegate = self
        pager.setViewControllers([page(at: index)], direction: .forward, animated: false)

        setUpTopBar()
        if ImageGallery.showsStrip(count: items.count) { setUpStrip() }

        dismissPan.delegate = self
        // One finger: two are a pinch.
        dismissPan.maximumNumberOfTouches = 1
        // A trackpad's two-finger swipe closes it too, on an iPad or a Mac.
        dismissPan.allowedScrollTypesMask = .continuous
        view.addGestureRecognizer(dismissPan)

        let tap = UITapGestureRecognizer(target: self, action: #selector(toggleChrome))
        tap.delegate = self
        view.addGestureRecognizer(tap)

        showing(index)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
        beginTurning()
        if hasStrip { strip.layoutIfNeeded() }
        markInStrip(index, animated: false)
        if opensOnGrid, !openedGrid {
            openedGrid = true
            showGrid(animated: false)
        }
    }

    /// The grid a "+N" opens on was shown once already.
    private var openedGrid = false

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { finish() }
    }

    /// A picture turns with an iPhone while its viewer is up, so a wide one
    /// can fill the screen (issue 5184): one hold, however often the viewer
    /// appears (Share's sheet closing over it), given back once by `finish`.
    private var turning = false

    func beginTurning() {
        guard !turning, !closed else { return }
        turning = true
        InterfaceOrientationGate.allowTurning()
    }

    /// Turned, the strip is as wide as the new screen: the picture shown
    /// goes back to its middle.
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.markInStrip(self.index, animated: false)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        topShade.frame = topBar.bounds
        bottomShade.frame = bottomShadeView.bounds
    }

    /// Removes every copy fetched for the viewer. Safe to call twice.
    func finish() {
        guard !closed else { return }
        closed = true
        if turning {
            turning = false
            InterfaceOrientationGate.endLandscape()
        }
        loads.values.forEach { $0.cancel() }
        loads.removeAll()
        thumbnails.cancel()
        for file in files.values { MediaPreviewPresenter.removeDirectory(file.ownedDirectory) }
        files.removeAll()
        onFinish?()
        onFinish = nil
    }

    // MARK: Chrome

    private func setUpTopBar() {
        topShade.colors = [UIColor.black.withAlphaComponent(0.6).cgColor, UIColor.black.withAlphaComponent(0).cgColor]
        topBar.layer.addSublayer(topShade)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(topBar)

        var done = UIButton.Configuration.plain()
        done.title = AppLocalization.string("Done")
        done.baseForegroundColor = .white
        doneButton.configuration = done
        doneButton.titleLabel?.adjustsFontForContentSizeCategory = true
        doneButton.addTarget(self, action: #selector(close), for: .touchUpInside)

        var share = UIButton.Configuration.plain()
        share.image = UIImage(systemName: "square.and.arrow.up")
        share.baseForegroundColor = .white
        shareButton.configuration = share
        shareButton.accessibilityLabel = AppLocalization.string("Share")
        shareButton.addTarget(self, action: #selector(shareCurrent), for: .touchUpInside)

        var gridConfiguration = UIButton.Configuration.plain()
        gridConfiguration.image = UIImage(systemName: "square.grid.2x2")
        gridConfiguration.baseForegroundColor = .white
        gridButton.configuration = gridConfiguration
        gridButton.accessibilityLabel = AppLocalization.string("Show all")
        gridButton.accessibilityValue = AppLocalization.string("\(items.count) images", table: .chat)
        gridButton.addTarget(self, action: #selector(gridTapped), for: .touchUpInside)
        gridButton.isHidden = !ImageGallery.showsStrip(count: items.count)

        titleLabel.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.textAlignment = .center
        counterLabel.font = .preferredFont(forTextStyle: .caption1)
        counterLabel.adjustsFontForContentSizeCategory = true
        counterLabel.textColor = UIColor.white.withAlphaComponent(0.7)
        counterLabel.textAlignment = .center

        let titles = UIStackView(arrangedSubviews: [titleLabel, counterLabel])
        titles.axis = .vertical
        titles.alignment = .center
        titles.spacing = 1
        titles.translatesAutoresizingMaskIntoConstraints = false
        doneButton.translatesAutoresizingMaskIntoConstraints = false
        shareButton.translatesAutoresizingMaskIntoConstraints = false
        gridButton.translatesAutoresizingMaskIntoConstraints = false
        [doneButton, titles, gridButton, shareButton].forEach(topBar.addSubview)
        doneButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        shareButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        gridButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            // As tall as its titles need at large text sizes, 56 pt at least.
            topBar.bottomAnchor.constraint(greaterThanOrEqualTo: guide.topAnchor, constant: 56),
            topBar.bottomAnchor.constraint(greaterThanOrEqualTo: titles.bottomAnchor, constant: 8),
            titles.topAnchor.constraint(greaterThanOrEqualTo: guide.topAnchor, constant: 4),
            doneButton.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 6),
            doneButton.centerYAnchor.constraint(equalTo: guide.topAnchor, constant: 26),
            shareButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -6),
            shareButton.centerYAnchor.constraint(equalTo: doneButton.centerYAnchor),
            gridButton.trailingAnchor.constraint(equalTo: shareButton.leadingAnchor),
            gridButton.centerYAnchor.constraint(equalTo: doneButton.centerYAnchor),
            titles.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
            {
                let centred = titles.centerYAnchor.constraint(equalTo: doneButton.centerYAnchor)
                centred.priority = .defaultHigh
                return centred
            }(),
            titles.leadingAnchor.constraint(greaterThanOrEqualTo: doneButton.trailingAnchor, constant: 8),
            titles.trailingAnchor.constraint(lessThanOrEqualTo: gridButton.leadingAnchor, constant: -8),
        ])
    }

    private func setUpStrip() {
        bottomShade.colors = [UIColor.black.withAlphaComponent(0).cgColor, UIColor.black.withAlphaComponent(0.6).cgColor]
        bottomShadeView.layer.addSublayer(bottomShade)
        bottomShadeView.isUserInteractionEnabled = false
        bottomShadeView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bottomShadeView)

        strip.dataSource = self
        strip.delegate = self
        strip.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(strip)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            strip.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -8),
            strip.heightAnchor.constraint(equalToConstant: ImageGalleryThumbnails.stripSide + 8),
            bottomShadeView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomShadeView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomShadeView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bottomShadeView.topAnchor.constraint(equalTo: strip.topAnchor, constant: -24),
        ])
    }

    /// Rings the picture shown in the strip and brings it into view.
    private func markInStrip(_ index: Int, animated: Bool) {
        guard hasStrip, strip.superview != nil, items.indices.contains(index) else { return }
        for cell in strip.visibleCells.compactMap({ $0 as? ImageGalleryThumbnailCell }) {
            cell.isCurrent = cell.index == index
        }
        // Before its first layout the strip has nothing to scroll; viewDidAppear does it then.
        guard strip.bounds.width > 0 else { return }
        strip.scrollToItem(at: IndexPath(item: index, section: 0), at: .centeredHorizontally,
                           animated: animated && !UIAccessibility.isReduceMotionEnabled)
    }

    /// Shows page `target` from the strip or the grid.
    private func jump(to target: Int) {
        guard items.indices.contains(target), target != index else { return }
        currentPage?.resetZoom()
        pager.setViewControllers([page(at: target)], direction: target > index ? .forward : .reverse, animated: false)
        showing(target)
        UIAccessibility.post(notification: .pageScrolled, argument: counterLabel.text)
    }

    // MARK: Grid

    @objc private func gridTapped() {
        showGrid(animated: true)
    }

    private func showGrid(animated: Bool) {
        guard grid == nil, ImageGallery.showsStrip(count: items.count) else { return }
        let controller = ImageGalleryGridController(items: items, current: index, thumbnails: thumbnails)
        controller.onPick = { [weak self] picked in
            guard let self else { return }
            self.hideGrid()
            self.jump(to: picked)
            self.setChromeHidden(false)
        }
        controller.onClose = { [weak self] in self?.closeGrid() }
        addChild(controller)
        controller.view.frame = view.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(controller.view)
        controller.didMove(toParent: self)
        grid = controller
        let still = !animated || UIAccessibility.isReduceMotionEnabled
        controller.view.alpha = still ? 1 : 0
        if !still { UIView.animate(withDuration: 0.2) { controller.view.alpha = 1 } }
        UIAccessibility.post(notification: .screenChanged, argument: controller.view)
    }

    private func hideGrid() {
        guard let grid else { return }
        self.grid = nil
        grid.willMove(toParent: nil)
        grid.view.removeFromSuperview()
        grid.removeFromParent()
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    /// The grid's Done or Escape: back to the picture, or, opened on the
    /// grid (a "+N"), the viewer closes.
    private func closeGrid() {
        if ImageGallery.closingGridClosesViewer(openedOnGrid: opensOnGrid) {
            close()
        } else {
            hideGrid()
        }
    }

    /// Escape and VoiceOver's escape: the grid first, then the viewer.
    private func escape() {
        if grid != nil { closeGrid() } else { close() }
    }

    @objc private func escapeKey() { escape() }

    @objc private func toggleChrome() {
        setChromeHidden(!chromeHidden)
    }

    private func setChromeHidden(_ hidden: Bool) {
        guard chromeHidden != hidden else { return }
        chromeHidden = hidden
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.2) {
            self.topBar.alpha = hidden ? 0 : 1
            // A single picture's viewer has no strip: don't make one just to hide it.
            if self.hasStrip { self.strip.alpha = hidden ? 0 : 1 }
            self.bottomShadeView.alpha = hidden ? 0 : 1
            self.setNeedsStatusBarAppearanceUpdate()
        }
        if hasStrip { strip.isUserInteractionEnabled = !hidden }
        setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    /// Updates the title and counter for page `index`, and fetches it and
    /// its neighbours.
    private func showing(_ newIndex: Int) {
        index = newIndex
        let item = items[newIndex]
        titleLabel.text = item.title
        counterLabel.text = items.count > 1 ? "\(newIndex + 1) / \(items.count)" : nil
        counterLabel.isHidden = items.count < 2
        shareButton.isEnabled = files[newIndex] != nil
        // A picture that failed (a dropped connection) is tried again each
        // time it is paged to; meanwhile it keeps its message.
        if ImageGallery.fetchesAgain(afterFailure: failed[newIndex]) {
            failed[newIndex] = nil
            madePages(newIndex).forEach { $0.showLoading() }
        }
        startLoading(newIndex)
        // Neighbours once this page's original is in, so a tap doesn't
        // start three large downloads at once.
        if loads[newIndex] == nil { startNeighbours(of: newIndex) }
        markInStrip(newIndex, animated: true)
        // Copies fetched for pages paged well past go now, so a long list
        // of large photos doesn't fill the phone; one paged back to is
        // fetched again (its decode is kept under its id, so it shows at
        // once if still cached).
        for (far, file) in files where abs(far - newIndex) > 1 && file.ownedDirectory != nil {
            MediaPreviewPresenter.removeDirectory(file.ownedDirectory)
            files[far] = nil
        }
    }

    @objc private func close() {
        guard !closed else { return }
        dismiss(animated: true)
    }

    @objc private func shareCurrent() {
        guard let file = files[index] else { return }
        let controller = UIActivityViewController(activityItems: [file.url],
                                                  applicationActivities: [SaveToHermesAlbumActivity()])
        if let popover = controller.popoverPresentationController {
            popover.sourceView = shareButton
            popover.sourceRect = shareButton.bounds
        }
        present(controller, animated: true)
    }

    // MARK: Pages

    private func page(at index: Int) -> ImageGalleryPageController {
        let page = ImageGalleryPageController(index: index, id: items[index].id, title: items[index].title, decoded: decoded)
        pages.add(page)
        // The row's copy first: it stays if the original can't be had.
        if index == placeholderIndex, let placeholder {
            page.show(placeholder: placeholder)
        }
        if let file = files[index] {
            page.show(file: file)
        } else if let tooLarge = failed[index], !ImageGallery.fetchesAgain(afterFailure: tooLarge) {
            // One fetched again when paged to keeps its spinner meanwhile.
            page.showFailure(tooLarge: tooLarge)
        }
        return page
    }

    private var currentPage: ImageGalleryPageController? {
        pager.viewControllers?.first as? ImageGalleryPageController
    }

    private func madePages(_ index: Int) -> [ImageGalleryPageController] {
        pages.allObjects.filter { $0.index == index }
    }

    private func startNeighbours(of index: Int) {
        for neighbour in ImageGallery.prefetchOrder(around: index, count: items.count).dropFirst() {
            startLoading(neighbour)
        }
    }

    private func startLoading(_ index: Int) {
        guard !closed, files[index] == nil, loads[index] == nil, failed[index] == nil else { return }
        let load = items[index].load
        let task = Task { @MainActor in await load() }
        loads[index] = task
        Task { @MainActor [weak self] in
            let outcome = await task.value
            guard let self, !self.closed else {
                MediaPreviewPresenter.removeDirectory(outcome.file?.ownedDirectory)
                return
            }
            self.loads[index] = nil
            if let file = outcome.file, abs(index - self.index) > 1, file.ownedDirectory != nil {
                // Paged well past while it arrived.
                MediaPreviewPresenter.removeDirectory(file.ownedDirectory)
            } else if let file = outcome.file {
                self.files[index] = file
                self.madePages(index).forEach { $0.show(file: file) }
                // A picture the strip had no small copy of gets one from it.
                self.thumbnails.originalArrived(index)
                if index == self.index { self.shareButton.isEnabled = true }
            } else {
                let tooLarge: Bool
                if case .tooLarge = outcome { tooLarge = true } else { tooLarge = false }
                self.failed[index] = tooLarge
                self.madePages(index).forEach { $0.showFailure(tooLarge: tooLarge) }
            }
            if index == self.index { self.startNeighbours(of: index) }
        }
    }

    private func go(by step: Int) {
        let target = index + step
        guard items.indices.contains(target) else { return }
        pager.setViewControllers([page(at: target)], direction: step > 0 ? .forward : .reverse,
                                 animated: !UIAccessibility.isReduceMotionEnabled)
        showing(target)
        UIAccessibility.post(notification: .pageScrolled, argument: counterLabel.text)
    }

    // MARK: Swipe down

    private var pagerScrollView: UIScrollView? {
        pager.view.subviews.compactMap { $0 as? UIScrollView }.first
    }

    @objc private func dismissPanned(_ pan: UIPanGestureRecognizer) {
        guard let page = currentPage else { return }
        let translation = pan.translation(in: view).y
        switch pan.state {
        case .began:
            // The pager stays put while the picture is dragged.
            pagerScrollView?.isScrollEnabled = false
            setChromeHidden(true)
        case .changed:
            page.dragOffset(CGPoint(x: pan.translation(in: view).x * 0.3, y: translation))
            backdrop.alpha = ImageGallery.backdropAlpha(translation: translation, height: view.bounds.height)
        case .ended, .cancelled, .failed:
            pagerScrollView?.isScrollEnabled = true
            let velocity = pan.velocity(in: view).y
            if pan.state == .ended,
               ImageGallery.dragCloses(translation: translation, velocity: velocity, height: view.bounds.height) {
                let distance = view.bounds.height * (translation < 0 ? -1 : 1)
                UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.22, delay: 0, options: .curveEaseOut) {
                    page.dragOffset(CGPoint(x: 0, y: distance))
                    self.backdrop.alpha = 0
                } completion: { _ in
                    self.dismiss(animated: false)
                }
            } else {
                UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.3, delay: 0,
                               usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
                    page.dragOffset(.zero)
                    self.backdrop.alpha = 1
                }
                setChromeHidden(false)
            }
        default:
            break
        }
    }

    // MARK: Keys and VoiceOver

    override var keyCommands: [UIKeyCommand]? {
        // Under the grid the arrows move its own focus, not the picture.
        let paging = grid == nil ? [
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(previousKey)),
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(nextKey)),
        ] : []
        let commands = paging + [
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escapeKey)),
        ]
        commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
        return commands
    }

    @objc private func previousKey() { go(by: -1) }
    @objc private func nextKey() { go(by: 1) }
}

/// The viewer's own view: VoiceOver's escape closes it, and a three-finger
/// swipe pages.
/// The top bar takes only its buttons' touches: a swipe, pinch or double
/// tap that starts over its shade or titles reaches the picture beneath.
private final class ImageGalleryBarView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit is UIControl ? hit : nil
    }
}

private final class ImageGalleryRootView: UIView {
    var onEscape: (() -> Void)?
    var onPage: ((Int) -> Bool)?

    override func accessibilityPerformEscape() -> Bool {
        onEscape?()
        return true
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        switch direction {
        case .left, .next: return onPage?(1) ?? false
        case .right, .previous: return onPage?(-1) ?? false
        default: return false
        }
    }
}

extension ImageGalleryViewController: UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        guard let page = viewController as? ImageGalleryPageController, page.index > 0 else { return nil }
        return self.page(at: page.index - 1)
    }

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        guard let page = viewController as? ImageGalleryPageController, page.index + 1 < items.count else { return nil }
        return self.page(at: page.index + 1)
    }

    func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        guard completed, let page = currentPage else { return }
        previousViewControllers.compactMap { $0 as? ImageGalleryPageController }.forEach { $0.resetZoom() }
        showing(page.index)
    }
}

extension ImageGalleryViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // The strip and the grid take their own touches: a tap there never
        // hides the bar, and a drag there never closes the viewer.
        guard let touched = touch.view else { return true }
        if let grid, touched.isDescendant(of: grid.view) { return false }
        return !(hasStrip && strip.superview != nil && touched.isDescendant(of: strip))
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPan else {
            // A tap on the bar's buttons is theirs; one on its shade or
            // titles shows or hides the bar.
            let point = gestureRecognizer.location(in: topBar)
            return chromeHidden || !(topBar.hitTest(point, with: nil) is UIControl)
        }
        // Only an up or down drag of a picture that isn't zoomed in: a
        // zoomed one pans, and a sideways drag pages.
        guard currentPage?.isZoomedIn == false else { return false }
        let velocity = dismissPan.velocity(in: view)
        return abs(velocity.y) > abs(velocity.x) * 1.2
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // The pager's and the picture's own pans run beside the drag; the
        // pager is held still while it lasts.
        gestureRecognizer === dismissPan && other is UIPanGestureRecognizer
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        // A single tap shows or hides the bar only once it isn't a double tap.
        guard gestureRecognizer !== dismissPan, let tap = other as? UITapGestureRecognizer else { return false }
        return tap.numberOfTapsRequired == 2
    }
}

extension ImageGalleryViewController: UICollectionViewDataSource, UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ImageGalleryThumbnailCell.reuseID, for: indexPath)
        if let cell = cell as? ImageGalleryThumbnailCell {
            thumbnails.configure(cell, at: indexPath.item, current: indexPath.item == index)
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        jump(to: indexPath.item)
    }
}

// MARK: - One page

@MainActor
final class ImageGalleryPageController: UIViewController, UIScrollViewDelegate {
    let index: Int
    private let pictureTitle: String
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let failureLabel = UILabel()
    private var shownFile: URL?
    private var decodeTask: Task<Void, Never>?
    private let decoded: NSCache<NSString, UIImage>
    /// The picture's id: its decode outlives the copy it came from.
    private let id: String

    init(index: Int, id: String, title: String, decoded: NSCache<NSString, UIImage>) {
        self.id = id
        self.index = index
        self.pictureTitle = title
        self.decoded = decoded
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var isZoomedIn: Bool { scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 4
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.decelerationRate = .fast
        view.addSubview(scrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.frame = scrollView.bounds
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = pictureTitle
        imageView.accessibilityTraits = .image
        scrollView.addSubview(imageView)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)

        failureLabel.text = AppLocalization.string("Image unavailable", table: .chat)
        failureLabel.textColor = UIColor.white.withAlphaComponent(0.75)
        failureLabel.font = .preferredFont(forTextStyle: .body)
        failureLabel.adjustsFontForContentSizeCategory = true
        failureLabel.numberOfLines = 0
        failureLabel.textAlignment = .center
        failureLabel.isHidden = true
        failureLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(failureLabel)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            failureLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            failureLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            failureLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            failureLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
        ])

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        if imageView.image == nil, failureLabel.isHidden { spinner.startAnimating() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Turned (or its window resized) while zoomed in, it starts again
        // from the size that fits the new screen.
        if isZoomedIn, laidOutIn != scrollView.bounds.size { resetZoom() }
        if !isZoomedIn { layoutPicture() }
    }

    /// The size the picture was last laid out in.
    private var laidOutIn = CGSize.zero

    /// The picture at its fitted size, centred; zooming scales it from there.
    private func layoutPicture() {
        let bounds = scrollView.bounds.size
        guard bounds.width > 0, bounds.height > 0 else { return }
        laidOutIn = bounds
        var fitted = bounds
        if let size = imageView.image?.size, size.width > 0, size.height > 0 {
            let fit = min(bounds.width / size.width, bounds.height / size.height)
            fitted = CGSize(width: size.width * fit, height: size.height * fit)
        }
        imageView.frame = CGRect(origin: .zero, size: fitted)
        scrollView.contentSize = fitted
        centrePicture()
    }

    private func centrePicture() {
        let bounds = scrollView.bounds.size
        let content = scrollView.contentSize
        let x = max(0, (bounds.width - content.width) / 2)
        let y = max(0, (bounds.height - content.height) / 2)
        scrollView.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func show(placeholder: UIImage) {
        loadViewIfNeeded()
        guard shownFile == nil else { return }
        imageView.image = placeholder
        layoutPicture()
        spinner.startAnimating()
    }

    func show(file: ImageGalleryFile) {
        loadViewIfNeeded()
        guard shownFile != file.url else { return }
        shownFile = file.url
        failureLabel.isHidden = true
        let url = file.url
        if let image = decoded.object(forKey: id as NSString) {
            spinner.stopAnimating()
            imageView.image = image
            if !isZoomedIn { layoutPicture() }
            return
        }
        if imageView.image == nil { spinner.startAnimating() }
        // Sharp at twice the fitted size, within what a phone decodes: the
        // pager holds three pages at once.
        let longest = max(view.bounds.width, view.bounds.height, 400) * max(traitCollection.displayScale, 2)
        let maxPixelSize = min(longest * scrollView.maximumZoomScale / 2, 3072)
        decodeTask?.cancel()
        decodeTask = Task { @MainActor [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                ImageGalleryDecoder.image(at: url, maxPixelSize: maxPixelSize)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.spinner.stopAnimating()
            if let image {
                // An animated picture's size is one frame's: count them all.
                let frames = max(image.images?.count ?? 1, 1)
                let cost = Int(image.size.width * image.scale * image.size.height * image.scale) * 4 * frames
                self.decoded.setObject(image, forKey: self.id as NSString, cost: cost)
                self.imageView.image = image
                if !self.isZoomedIn { self.layoutPicture() }
            } else if self.imageView.image == nil {
                self.failureLabel.isHidden = false
            }
        }
    }

    /// Fetching again after a failure.
    func showLoading() {
        loadViewIfNeeded()
        failureLabel.isHidden = true
        spinner.startAnimating()
    }

    func showFailure(tooLarge: Bool = false) {
        loadViewIfNeeded()
        spinner.stopAnimating()
        failureLabel.text = tooLarge
            ? AppLocalization.string("Too large to open on this phone")
            : AppLocalization.string("Image unavailable", table: .chat)
        // The row's own copy stays if the original can't be had.
        failureLabel.isHidden = imageView.image != nil
    }

    func resetZoom() {
        guard isViewLoaded else { return }
        scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
    }

    /// Moves the picture with a swipe down (or back to `.zero`).
    func dragOffset(_ offset: CGPoint) {
        guard isViewLoaded else { return }
        let scale = 1 - min(abs(offset.y) / max(view.bounds.height, 1), 1) * 0.25
        scrollView.transform = CGAffineTransform(translationX: offset.x, y: offset.y).scaledBy(x: scale, y: scale)
    }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        if isZoomedIn {
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            return
        }
        let point = tap.location(in: imageView)
        let scale = min(scrollView.maximumZoomScale, 2.5)
        let size = CGSize(width: scrollView.bounds.width / scale, height: scrollView.bounds.height / scale)
        scrollView.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                   width: size.width, height: size.height), animated: true)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centrePicture()
    }
}

/// Decodes a picture for the viewer, off the main actor.
enum ImageGalleryDecoder {
    /// Frames an animated picture keeps, and the most its frames take
    /// decoded together: the pager holds three pages at once.
    static let maxAnimatedFrames = 120
    static let animatedMaxBytes = 32 * 1024 * 1024

    static func image(at url: URL, maxPixelSize: CGFloat) -> UIImage? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        if let animated = animatedImage(data) { return animated }
        guard case .image(let image) = BoundedRemoteImage.decode(data, maxPixelSize: maxPixelSize) else { return nil }
        return image
    }

    /// A GIF or animated PNG, as Quick Look played it; nil for a still.
    static func animatedImage(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return nil }
        let kept = min(count, maxAnimatedFrames)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceThumbnailMaxPixelSize: animatedMaxPixelSize(source, frames: kept),
        ]
        var frames: [UIImage] = []
        var duration: Double = 0
        for frame in 0..<kept {
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, frame, options as CFDictionary) else { continue }
            frames.append(UIImage(cgImage: image))
            duration += frameDuration(source, frame)
        }
        guard frames.count > 1 else { return frames.first }
        return UIImage.animatedImage(with: frames, duration: duration)
    }

    /// The longer side each of `frames` frames is drawn at, so together
    /// they stay within `animatedMaxBytes`, and never above 1,024 px.
    static func animatedMaxPixelSize(_ source: CGImageSource, frames: Int) -> CGFloat {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = CGFloat((properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 1024)
        let height = CGFloat((properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 1024)
        return animatedMaxPixelSize(width: width, height: height, frames: frames)
    }

    static func animatedMaxPixelSize(width: CGFloat, height: CGFloat, frames: Int) -> CGFloat {
        let longest = max(width, height, 1)
        let pixels = max(width * height, 1)
        let budget = CGFloat(animatedMaxBytes) / 4 / CGFloat(max(frames, 1))
        let scale = min(1, (budget / pixels).squareRoot())
        return max(64, min(1024, (longest * scale).rounded(.down)))
    }

    private static func frameDuration(_ source: CGImageSource, _ index: Int) -> Double {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let dictionary = (properties?[kCGImagePropertyGIFDictionary] ?? properties?[kCGImagePropertyPNGDictionary]) as? [CFString: Any]
        let delay = (dictionary?[kCGImagePropertyGIFUnclampedDelayTime] ?? dictionary?[kCGImagePropertyGIFDelayTime]
            ?? dictionary?[kCGImagePropertyAPNGUnclampedDelayTime] ?? dictionary?[kCGImagePropertyAPNGDelayTime]) as? Double
        // Browsers play a delay under 20 ms at 100 ms.
        guard let delay, delay >= 0.02 else { return 0.1 }
        return delay
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        return UIFont(descriptor: descriptor, size: 0)
    }
}


/// The share sheet's Save to Hermes Album: the picture goes into an album
/// called Hermes in Photos, made the first time.
final class SaveToHermesAlbumActivity: UIActivity {
    private var file: URL?

    override class var activityCategory: UIActivity.Category { .action }
    override var activityType: UIActivity.ActivityType? { UIActivity.ActivityType("com.milim.relay.save-to-hermes-album") }
    override var activityTitle: String? { AppLocalization.string("Save to Hermes Album", table: .chat) }
    override var activityImage: UIImage? { UIImage(systemName: "rectangle.stack.badge.plus") }

    override func canPerform(withActivityItems activityItems: [Any]) -> Bool {
        activityItems.contains { ($0 as? URL)?.isFileURL == true }
    }

    override func prepare(withActivityItems activityItems: [Any]) {
        file = activityItems.lazy.compactMap { $0 as? URL }.first { $0.isFileURL }
    }

    override func perform() {
        guard let file else {
            activityDidFinish(false)
            return
        }
        Task { @MainActor in
            do {
                try await PhonePhotoAlbum.save(fileURL: file)
                Haptics.success()
                activityDidFinish(true)
            } catch {
                Haptics.error()
                activityDidFinish(false)
            }
        }
    }
}
