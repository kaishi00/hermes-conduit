//
//  ImageGalleryThumbnails.swift
//  Conduit
//
//  The picture viewer's strip along the bottom and its grid of every
//  picture (desktop issue 1161): small copies of the pictures it pages
//  through, a tap on one showing it. A small copy comes from what the phone
//  holds already (the row's decoded picture, the copy kept on the phone,
//  the photo on this device, a web picture decoded for its row) and never
//  from a fetch, so a long chat's strip costs no downloads; one the phone
//  doesn't hold shows a symbol until the viewer has its original.
//

import ImageIO
import SwiftUI
import UIKit

/// The pixels a small copy is decoded to: sharp in a grid tile.
let imageGalleryThumbnailPixels: CGFloat = 360

@MainActor
final class ImageGalleryThumbnails {
    /// A strip tile's side, in points.
    static let stripSide: CGFloat = 46

    private let items: [ImageGalleryItem]
    /// The original the viewer has for a page, when it has one.
    private let original: (Int) -> URL?
    private let made: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()
    private var tasks: [Int: Task<Void, Never>] = [:]
    /// Pages with no small copy to be had yet: tried again once the
    /// original arrives.
    private var missing = Set<Int>()
    /// The cells showing each page, in the strip and the grid alike.
    private let cells = NSHashTable<ImageGalleryThumbnailCell>.weakObjects()

    init(items: [ImageGalleryItem], original: @escaping (Int) -> URL?) {
        self.items = items
        self.original = original
    }

    /// The strip: one row of tiles, scrolled sideways.
    static func strip() -> UICollectionView {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.itemSize = CGSize(width: stripSide, height: stripSide)
        layout.minimumLineSpacing = 6
        layout.sectionInset = UIEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        let strip = UICollectionView(frame: .zero, collectionViewLayout: layout)
        strip.backgroundColor = .clear
        strip.showsHorizontalScrollIndicator = false
        strip.register(ImageGalleryThumbnailCell.self, forCellWithReuseIdentifier: ImageGalleryThumbnailCell.reuseID)
        return strip
    }

    /// Sets `cell` up for page `index`, its small copy now or once made.
    func configure(_ cell: ImageGalleryThumbnailCell, at index: Int, current: Bool) {
        guard items.indices.contains(index) else { return }
        cells.add(cell)
        cell.show(index: index, title: items[index].title, image: made.object(forKey: items[index].id as NSString))
        cell.isCurrent = current
        make(index)
    }

    /// The viewer has page `index`'s original: one without a small copy
    /// gets one from it.
    func originalArrived(_ index: Int) {
        guard missing.remove(index) != nil else { return }
        make(index)
    }

    func cancel() {
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
    }

    private func make(_ index: Int) {
        let item = items[index]
        guard made.object(forKey: item.id as NSString) == nil, tasks[index] == nil else { return }
        let file = original(index)
        tasks[index] = Task { @MainActor [weak self] in
            var image = await item.thumbnail?()
            if image == nil, let file {
                image = await Self.image(at: file)
            }
            guard let self, !Task.isCancelled else { return }
            self.tasks[index] = nil
            switch Self.next(made: image != nil, hadOriginal: file != nil, hasOriginalNow: self.original(index) != nil) {
            case .show:
                break
            case .makeAgain:
                // The original arrived while this one was being made: make it from that.
                self.make(index)
                return
            case .waitForOriginal:
                self.missing.insert(index)
                return
            }
            guard let image else { return }
            self.made.setObject(image, forKey: item.id as NSString, cost: TranscriptPictureMemory.bitmapCost(of: image))
            for cell in self.cells.allObjects where cell.index == index {
                cell.show(index: index, title: item.title, image: image)
            }
        }
    }

    /// What a page's small copy does once its try ends.
    enum Next: Equatable {
        /// It was made: the strip and the grid show it.
        case show
        /// None, but the viewer's original came in during the try: made
        /// again, from that.
        case makeAgain
        /// None, and no original yet: a symbol until the original arrives
        /// (`originalArrived`), never a fetch of its own.
        case waitForOriginal
    }

    /// Where a try that made `made` (or not) goes, having started with the
    /// original or without it, and with it there now or not (issue 3862).
    nonisolated static func next(made: Bool, hadOriginal: Bool, hasOriginalNow: Bool) -> Next {
        if made { return .show }
        return !hadOriginal && hasOriginalNow ? .makeAgain : .waitForOriginal
    }

    // MARK: Small copies from what the phone holds

    /// A small copy of the picture in `file`, decoded off the main actor.
    nonisolated static func image(at file: URL) async -> UIImage? {
        await Task.detached(priority: .utility) { downsample(file) }.value
    }

    nonisolated static func downsample(_ file: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: imageGalleryThumbnailPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    /// A picture from Hermes kept under `key`: decoded in memory for its
    /// row, else the copy kept on the phone.
    static func kept(_ key: String?) async -> UIImage? {
        guard let key else { return nil }
        if let image = TranscriptPictureMemory.image(for: key) { return image }
        return await Task.detached(priority: .utility) { () -> UIImage? in
            guard let file = TranscriptImageCache.cachedFile(for: key) else { return nil }
            return downsample(file)
        }.value
    }

    /// The photo on this device, at `path`, while it is still there.
    static func local(_ file: URL?) async -> UIImage? {
        guard let file else { return nil }
        if let preview = TranscriptPictureMemory.previews.object(forKey: file.path as NSString) { return preview }
        return await image(at: file)
    }
}

/// One small picture in the strip or the grid; the one shown is ringed.
final class ImageGalleryThumbnailCell: UICollectionViewCell {
    static let reuseID = "ImageGalleryThumbnailCell"

    private(set) var index = -1
    private let imageView = UIImageView()
    private let symbol = UIImageView(image: UIImage(systemName: "photo"))

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        contentView.layer.cornerRadius = 6
        contentView.layer.cornerCurve = .continuous
        contentView.clipsToBounds = true
        symbol.tintColor = UIColor.white.withAlphaComponent(0.6)
        symbol.contentMode = .center
        symbol.frame = contentView.bounds
        symbol.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(symbol)
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.frame = contentView.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(imageView)
        isAccessibilityElement = true
        accessibilityTraits = [.button, .image]
        updateRing()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The picture the viewer shows, ringed.
    var isCurrent = false {
        didSet { updateRing() }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        index = -1
        isCurrent = false
        imageView.image = nil
        symbol.isHidden = false
    }

    func show(index: Int, title: String, image: UIImage?) {
        self.index = index
        imageView.image = image
        symbol.isHidden = image != nil
        accessibilityLabel = title
    }

    private func updateRing() {
        contentView.layer.borderWidth = isCurrent ? 2 : 0
        contentView.layer.borderColor = UIColor.white.cgColor
        contentView.alpha = isCurrent ? 1 : 0.75
        if isCurrent { accessibilityTraits.insert(.selected) } else { accessibilityTraits.remove(.selected) }
    }
}

/// Every picture the viewer pages through as a grid over it, from its grid
/// button or a mosaic's "+N"; a tap opens one, Done or Escape closes it.
@MainActor
final class ImageGalleryGridController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate {
    var onPick: ((Int) -> Void)?
    var onClose: (() -> Void)?

    private let items: [ImageGalleryItem]
    private let current: Int
    private let thumbnails: ImageGalleryThumbnails
    private lazy var collection: UICollectionView = {
        let layout = UICollectionViewCompositionalLayout { _, environment in
            // Three to a row on a phone, more as the width allows.
            let width = environment.container.effectiveContentSize.width
            let columns = max(3, Int(width / 140))
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1 / CGFloat(columns)),
                                                                heightDimension: .fractionalWidth(1 / CGFloat(columns))))
            item.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 2, bottom: 2, trailing: 2)
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .fractionalWidth(1),
                                                                             heightDimension: .fractionalWidth(1 / CGFloat(columns))),
                                                           repeatingSubitem: item, count: columns)
            let section = NSCollectionLayoutSection(group: group)
            section.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 24, trailing: 10)
            return section
        }
        let collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collection.backgroundColor = .clear
        collection.register(ImageGalleryThumbnailCell.self, forCellWithReuseIdentifier: ImageGalleryThumbnailCell.reuseID)
        collection.dataSource = self
        collection.delegate = self
        return collection
    }()

    init(items: [ImageGalleryItem], current: Int, thumbnails: ImageGalleryThumbnails) {
        self.items = items
        self.current = current
        self.thumbnails = thumbnails
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.94)
        view.accessibilityViewIsModal = true

        let title = UILabel()
        title.text = AppLocalization.string("\(items.count) images", table: .chat)
        title.font = .preferredFont(forTextStyle: .headline)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = .white
        title.accessibilityTraits = .header

        var done = UIButton.Configuration.plain()
        done.title = AppLocalization.string("Done")
        done.baseForegroundColor = .white
        let doneButton = UIButton(configuration: done)
        doneButton.titleLabel?.adjustsFontForContentSizeCategory = true
        doneButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)

        [title, doneButton, collection].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview($0)
        }
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            doneButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -6),
            doneButton.centerYAnchor.constraint(equalTo: guide.topAnchor, constant: 26),
            title.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
            title.centerYAnchor.constraint(equalTo: doneButton.centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: doneButton.leadingAnchor, constant: -8),
            collection.topAnchor.constraint(greaterThanOrEqualTo: guide.topAnchor, constant: 52),
            // A large text size's taller title pushes the grid down rather than over it.
            collection.topAnchor.constraint(greaterThanOrEqualTo: title.bottomAnchor, constant: 8),
            collection.topAnchor.constraint(greaterThanOrEqualTo: doneButton.bottomAnchor, constant: 4),
            collection.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            collection.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            collection.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        let snug = collection.topAnchor.constraint(equalTo: guide.topAnchor, constant: 52)
        snug.priority = .defaultHigh
        snug.isActive = true
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard items.indices.contains(current) else { return }
        // The picture under the grid, ringed and in view.
        collection.layoutIfNeeded()
        collection.scrollToItem(at: IndexPath(item: current, section: 0), at: .centeredVertically, animated: false)
    }

    override func accessibilityPerformEscape() -> Bool {
        onClose?()
        return true
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ImageGalleryThumbnailCell.reuseID, for: indexPath)
        if let cell = cell as? ImageGalleryThumbnailCell {
            thumbnails.configure(cell, at: indexPath.item, current: indexPath.item == current)
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        onPick?(indexPath.item)
    }
}
