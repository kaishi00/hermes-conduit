import XCTest
import UIKit
import UniformTypeIdentifiers
import ImageIO
@testable import Conduit

/// The picture viewer pages through the pictures around the one tapped and
/// closes on a swipe down. These cover the pure pieces: which pictures a
/// chat, a room or a reply lists, in what order, where the tapped one sits,
/// and when a drag closes the viewer.
///
/// An extension rather than its own class, as the media preview tests are:
/// the CI planner caps sequential batches per lane.
extension MarkdownLargeDocumentTests {

    @MainActor
    private func galleryAppState() throws -> AppState {
        let suiteName = "image-gallery-tests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return AppState(defaults: defaults, loadSavedConnection: false)
    }

    private func galleryMessage(_ id: String, _ role: MessageRole, _ content: String,
                                attachments: [Attachment]? = nil, tool: ToolActivity? = nil) -> ChatMessage {
        ChatMessage(id: id, role: role, content: content, timestamp: "", tool: tool, attachments: attachments)
    }

    /// A strip's small copy comes only from what the phone holds, never a
    /// fetch: the row's decode or kept copy, the photo on this device, else
    /// the viewer's original once it has it (issue 3862).
    @MainActor
    func testGalleryThumbnailSourcesNeverFetch() async throws {
        XCTAssertEqual(ImageGalleryThumbnails.next(made: true, hadOriginal: false, hasOriginalNow: false), .show)
        XCTAssertEqual(ImageGalleryThumbnails.next(made: false, hadOriginal: false, hasOriginalNow: true), .makeAgain,
                       "the original came in while it was being made")
        XCTAssertEqual(ImageGalleryThumbnails.next(made: false, hadOriginal: false, hasOriginalNow: false), .waitForOriginal)
        XCTAssertEqual(ImageGalleryThumbnails.next(made: false, hadOriginal: true, hasOriginalNow: true), .waitForOriginal,
                       "an original that didn't decode isn't tried again")

        let nothing = await ImageGalleryThumbnails.kept(nil)
        XCTAssertNil(nothing)
        let keptNowhere = await ImageGalleryThumbnails.kept("never-kept-\(UUID().uuidString)")
        XCTAssertNil(keptNowhere, "a picture the phone doesn't hold isn't fetched")
        let noPhoto = await ImageGalleryThumbnails.local(nil)
        XCTAssertNil(noPhoto)
        let gone = await ImageGalleryThumbnails.local(FileManager.default.temporaryDirectory.appendingPathComponent("gone-\(UUID().uuidString).png"))
        XCTAssertNil(gone, "a photo no longer on the device")

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("strip-\(UUID().uuidString).png")
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 800)).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
        }
        try picture.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let small = try XCTUnwrap(ImageGalleryThumbnails.downsample(file))
        XCTAssertLessThanOrEqual(max(small.size.width, small.size.height) * small.scale, CGFloat(imageGalleryThumbnailPixels),
                                 "decoded small, not at full size")
    }

    @MainActor
    func testGalleryListsAChatsPicturesInOrder() throws {
        let appState = try galleryAppState()
        let resolver = GatewayMediaDataURLResolver(appState: appState, profile: "default")
        let photo = Attachment(id: "a1", name: "beach.jpg", uri: "/root/.hermes/images/beach.jpg", mimeType: "image/jpeg", kind: .image)
        let report = Attachment(id: "a2", name: "report.pdf", uri: "/root/report.pdf", mimeType: "application/pdf", kind: .document)
        let screenshot = ToolActivity(
            name: "browser_vision",
            output: #"{"screenshot_path": "/tmp/shot.png", "analysis": "A page"}"#,
            status: .complete
        )
        let messages = [
            galleryMessage("u1", .user, "Look at these\n\n![sky](https://example.com/sky.png)", attachments: [photo, report]),
            galleryMessage("a1", .assistant, "Here you go\n\nMEDIA:/root/out/chart.png\n\nMEDIA:/root/out/clip.mp4"),
            galleryMessage("t1", .tool, "", tool: screenshot),
            galleryMessage("r1", .reasoning, "![not drawn](https://example.com/thinking.png)"),
            // The same picture again shows once, where it first showed.
            galleryMessage("a2", .assistant, "Again:\n\nMEDIA:/root/out/chart.png"),
        ]

        let ids = ChatImageGallery.items(in: messages, resolver: resolver).map(\.id)

        XCTAssertEqual(ids, [
            ImageGalleryItem.webID("https://example.com/sky.png"),
            ImageGalleryItem.mediaID(path: "/root/.hermes/images/beach.jpg"),
            ImageGalleryItem.mediaID(path: "/root/out/chart.png"),
            ImageGalleryItem.mediaID(path: "/tmp/shot.png"),
        ], "text pictures, then attachments, then tool pictures; no video, document or thinking")
    }

    @MainActor
    func testGalleryWithoutAResolverListsOnlyWebPictures() {
        let messages = [galleryMessage("a1", .assistant, "MEDIA:/root/out/chart.png\n\n![](https://example.com/a.png)")]

        XCTAssertEqual(ChatImageGallery.items(in: messages, resolver: nil).map(\.id),
                       [ImageGalleryItem.webID("https://example.com/a.png")],
                       "a surface with no gateway resolver draws no MEDIA: pictures, so none page")
    }

    @MainActor
    func testGalleryPlacesTheTappedPictureAndFallsBackToItAlone() {
        let item = { (id: String) in ImageGalleryItem(id: id, title: id) { .unavailable } }
        let listed = [item("a"), item("b"), item("a"), item("c")]

        let placed = ImageGallery.placing(item("c"), in: listed)
        XCTAssertEqual(placed.items.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(placed.index, 2)

        let missing = ImageGallery.placing(item("z"), in: listed)
        XCTAssertEqual(missing.items.map(\.id), ["z"], "a picture its list doesn't have opens alone")
        XCTAssertEqual(missing.index, 0)
    }

    @MainActor
    func testRoomGalleryListsMessagePicturesOnly() {
        func event(_ seq: Int, _ kind: String, _ text: String) -> GroupEvent {
            GroupEvent(
                roomID: "room",
                seq: seq,
                eventID: "e\(seq)",
                kind: kind,
                actor: GroupActor(kind: "member", id: "atlas", profile: "atlas", displayName: "Atlas", connectionID: nil),
                authorityEpoch: nil,
                payload: ["text": .string(text)],
                createdAt: 0
            )
        }
        let events = [
            event(1, "message.user", "![one](https://example.com/1.png)"),
            event(2, "turn.started", "![skip](https://example.com/skip.png)"),
            event(3, "message.member", "Two\n\n![two](https://example.com/2.png)"),
        ]

        XCTAssertEqual(GroupRoomImageGallery.items(in: events).map(\.id), [
            ImageGalleryItem.webID("https://example.com/1.png"),
            ImageGalleryItem.webID("https://example.com/2.png"),
        ])
    }

    @MainActor
    func testRoomGalleryListsOnlyTheWorkUpdatePicturesItsBubbleShows() {
        let work = GroupEvent(
            roomID: "room", seq: 1, eventID: "e1", kind: "message.user",
            actor: GroupActor(kind: "user", id: "cron:conduit-work-default-W1", profile: nil,
                              displayName: "Furina's work", connectionID: nil),
            authorityEpoch: nil,
            payload: ["text": .string("![hidden](https://example.com/hidden.png)\n- W1 finished.\n- ![shown](https://example.com/shown.png)")],
            createdAt: 0
        )
        XCTAssertEqual(GroupRoomImageGallery.items(in: [work]).map(\.id), [
            ImageGalleryItem.webID("https://example.com/shown.png"),
        ], "a picture the bubble hides doesn't page")
        let nightly = GroupEvent(
            roomID: "room", seq: 2, eventID: "e2", kind: "message.user",
            actor: GroupActor(kind: "user", id: "cron:job42", profile: nil, displayName: "Nightly", connectionID: nil),
            authorityEpoch: nil, payload: ["text": .string("![chart](https://example.com/chart.png)")], createdAt: 0
        )
        XCTAssertEqual(GroupRoomImageGallery.items(in: [nightly]).map(\.id), [
            ImageGalleryItem.webID("https://example.com/chart.png"),
        ], "any other scheduled post pages its whole post's pictures")
    }

    /// Pictures sent into the room page first in their message, read from
    /// the room's files, only where those can be read (issue 2035); a
    /// picture `/room-files` didn't store, and any other file, don't.
    @MainActor
    func testRoomGalleryListsAMessagesSentPicturesFirst() throws {
        let appState = try galleryAppState()
        let files = GatewayMediaDataURLResolver(
            appState: appState, profile: "room-files", source: .roomFiles,
            roomFileReads: .init(pluginPictures: true, pluginFiles: true)
        )
        let sent = GroupEvent(
            roomID: "room", seq: 1, eventID: "e1", kind: "message.user",
            actor: GroupActor(kind: "user", id: "user", profile: nil, displayName: nil, connectionID: nil),
            authorityEpoch: nil,
            payload: ["text": .string(
                "@file:/h/conduit/room-files/20261108-a/photo.jpg\n@file:/h/elsewhere/other.jpg\n"
                    + "@file:/h/conduit/room-files/20261108-b/notes.pdf\n\nLook\n\n![web](https://example.com/w.png)"
            )],
            createdAt: 0
        )
        XCTAssertEqual(GroupRoomImageGallery.items(in: [sent], files: files).map(\.id), [
            ImageGalleryItem.mediaID(path: "/h/conduit/room-files/20261108-a/photo.jpg"),
            ImageGalleryItem.webID("https://example.com/w.png"),
        ])
        XCTAssertTrue(GroupRoomFilesClient.isStoredPicture(Attachment(
            id: "a", name: "photo.jpg", uri: "/h/conduit/room-files/20261108-a/photo.jpg", mimeType: "image/jpeg", kind: .image
        )))
        XCTAssertEqual(GroupRoomImageGallery.items(in: [sent]).map(\.id), [
            ImageGalleryItem.webID("https://example.com/w.png"),
        ], "where the room's files can't be read, its pictures stay names")

        // Hermes' own attachments page first too, where Hermes downloads
        // them; a scheduled post's don't, as its bubble draws none.
        let hermesFiles = GatewayMediaDataURLResolver(
            appState: appState, profile: "room-files", source: .roomFiles,
            roomFileReads: .init(hermesAttachments: true)
        )
        let manifest: AnyCodable = .array([.object([
            "attachment_id": .string("a1"), "kind": .string("image"), "name": .string("cat.png"),
            "size": .number(12), "mime": .string("image/png"),
        ])])
        let attached = GroupEvent(
            roomID: "room", seq: 2, eventID: "e2", kind: "message.user",
            actor: GroupActor(kind: "user", id: "user", profile: nil, displayName: nil, connectionID: nil),
            authorityEpoch: nil, payload: ["text": .string("Look"), "attachments": manifest], createdAt: 0
        )
        let picture = GroupRoomAttachment(attachmentID: "a1", kind: "image", name: "cat.png", size: 12, mime: "image/png")
        XCTAssertEqual(GroupRoomImageGallery.items(in: [attached], files: hermesFiles).map(\.id), [
            ImageGalleryItem.mediaID(path: picture.path(roomID: "room")),
        ])
        XCTAssertTrue(GroupRoomImageGallery.items(in: [attached], files: files).isEmpty,
                      "a room whose Hermes doesn't download them keeps them names")
        let scheduled = GroupEvent(
            roomID: "room", seq: 3, eventID: "e3", kind: "message.user",
            actor: GroupActor(kind: "user", id: "cron:nightly", profile: nil, displayName: "Nightly", connectionID: nil),
            authorityEpoch: nil, payload: ["text": .string("Report"), "attachments": manifest], createdAt: 0
        )
        XCTAssertTrue(scheduled.isScheduledPost)
        XCTAssertTrue(GroupRoomImageGallery.items(in: [scheduled], files: hermesFiles).isEmpty,
                      "a scheduled post's bubble draws no attachments, so its viewer lists none")
    }

    @MainActor
    func testRoomGalleryListsAMembersMediaPicturesThroughItsResolver() throws {
        let appState = try galleryAppState()
        let resolver = GatewayMediaDataURLResolver(appState: appState, profile: "furina")
        func event(_ seq: Int, _ kind: String, _ text: String) -> GroupEvent {
            GroupEvent(
                roomID: "room",
                seq: seq,
                eventID: "e\(seq)",
                kind: kind,
                actor: GroupActor(kind: "member", id: "furina", profile: "furina", displayName: "Furina", connectionID: nil),
                authorityEpoch: nil,
                payload: ["text": .string(text)],
                createdAt: 0
            )
        }
        let events = [
            event(1, "message.user", "MEDIA:/root/mine.png"),
            event(2, "message.member", "Here:\n\nMEDIA: /root/.hermes/cache/images/bow.png\n\nMEDIA: /root/.hermes/cache/images/clip.mp4"),
        ]

        XCTAssertEqual(GroupRoomImageGallery.items(in: events) { _ in resolver }.map(\.id), [
            ImageGalleryItem.mediaID(path: "/root/.hermes/cache/images/bow.png"),
        ], "a member's picture pages; the user's own MEDIA: line stays text, and a video isn't a picture")
        XCTAssertEqual(GroupRoomImageGallery.items(in: events).map(\.id), [],
                       "a member with no resolver (another gateway's bot) draws no MEDIA: pictures")
    }

    @MainActor
    func testRoomGalleryReadsEachMembersPicturesThroughItsOwnResolver() throws {
        let appState = try galleryAppState()
        let resolvers = [
            "furina": GatewayMediaDataURLResolver(appState: appState, profile: "furina"),
            "nahida": GatewayMediaDataURLResolver(appState: appState, profile: "nahida"),
        ]
        func event(_ seq: Int, _ who: String, _ path: String) -> GroupEvent {
            GroupEvent(
                roomID: "room",
                seq: seq,
                eventID: "e\(seq)",
                kind: "message.member",
                actor: GroupActor(kind: "member", id: who, profile: who, displayName: who, connectionID: nil),
                authorityEpoch: nil,
                payload: ["text": .string("MEDIA: \(path)")],
                createdAt: 0
            )
        }
        let events = [
            event(1, "furina", "/root/.hermes/cache/images/bow.png"),
            event(2, "nahida", "/root/.hermes/cache/images/leaf.png"),
            event(3, "wanderer", "/root/.hermes/cache/images/hat.png"),
        ]
        var asked: [String] = []
        let items = GroupRoomImageGallery.items(in: events) { event in
            asked.append(event.actor.id)
            return resolvers[event.actor.id]
        }

        XCTAssertEqual(asked, ["furina", "nahida", "wanderer"], "each member message asks for its own speaker's resolver")
        XCTAssertEqual(items.map(\.id), [
            ImageGalleryItem.mediaID(path: "/root/.hermes/cache/images/bow.png"),
            ImageGalleryItem.mediaID(path: "/root/.hermes/cache/images/leaf.png"),
        ], "a member with no resolver (another gateway's bot) adds no picture")
    }

    /// The same media path sent by two members (under two profiles) is one
    /// picture in the gallery: the first message's resolver reads it, and the
    /// list pages it once (#4765).
    @MainActor
    func testRoomGalleryListsAMediaPathTwoProfilesShareOnce() throws {
        let appState = try galleryAppState()
        let resolvers = [
            "furina": GatewayMediaDataURLResolver(appState: appState, profile: "furina"),
            "nahida": GatewayMediaDataURLResolver(appState: appState, profile: "nahida"),
        ]
        func event(_ seq: Int, _ who: String, _ path: String) -> GroupEvent {
            GroupEvent(
                roomID: "room",
                seq: seq,
                eventID: "e\(seq)",
                kind: "message.member",
                actor: GroupActor(kind: "member", id: who, profile: who, displayName: who, connectionID: nil),
                authorityEpoch: nil,
                payload: ["text": .string("MEDIA: \(path)")],
                createdAt: 0
            )
        }
        let shared = "/root/.hermes/cache/images/shared.png"
        let events = [event(1, "furina", shared), event(2, "nahida", shared)]
        let items = GroupRoomImageGallery.items(in: events) { event in resolvers[event.actor.id] }
        XCTAssertEqual(items.map(\.id), [ImageGalleryItem.mediaID(path: shared)],
                       "the same path under two profiles lists once")
    }

    func testGalleryPrefilterKeepsEveryPictureSource() {
        XCTAssertTrue(ChatImageGallery.mayHoldPictures("![a](b.png)"))
        XCTAssertTrue(ChatImageGallery.mayHoldPictures("https://example.com/a.png"))
        XCTAssertTrue(ChatImageGallery.mayHoldPictures("media:/root/a.png"))
        XCTAssertTrue(ChatImageGallery.mayHoldPictures("::preview{file=\"/root/a.png\"}"))
        XCTAssertFalse(ChatImageGallery.mayHoldPictures("Just words, no pictures."))
        XCTAssertFalse(ChatImageGallery.mayHoldPictures("See https://example.com/docs for more."),
                       "a link to a page alone doesn't parse the message")
    }

    func testSwipeDownClosesPastAFifthOrWhenFlung() {
        XCTAssertFalse(ImageGallery.dragCloses(translation: 60, velocity: 100, height: 800), "a short drag springs back")
        XCTAssertTrue(ImageGallery.dragCloses(translation: 200, velocity: 100, height: 800), "past a fifth of the screen")
        XCTAssertTrue(ImageGallery.dragCloses(translation: 40, velocity: 1400, height: 800), "a fling")
        XCTAssertTrue(ImageGallery.dragCloses(translation: -220, velocity: -300, height: 800), "upwards too, as Photos")
        XCTAssertFalse(ImageGallery.dragCloses(translation: 200, velocity: -1400, height: 800), "flung back towards the middle")
        XCTAssertFalse(ImageGallery.dragCloses(translation: 8, velocity: 2000, height: 800), "a twitch is not a swipe")
    }

    func testAnimatedPicturesStayWithinTheirMemoryBudget() {
        let frames = 120
        let side = ImageGalleryDecoder.animatedMaxPixelSize(width: 1024, height: 768, frames: frames)
        let drawn = side * side * 768 / 1024 * 4 * CGFloat(frames)
        XCTAssertLessThanOrEqual(drawn, CGFloat(ImageGalleryDecoder.animatedMaxBytes))
        XCTAssertEqual(ImageGalleryDecoder.animatedMaxPixelSize(width: 200, height: 200, frames: 4), 200,
                       "a small GIF keeps its own size")
    }

    @MainActor
    func testViewerRemovesItsCopiesWhenItCloses() async throws {
        let first = try XCTUnwrap(MediaPreviewPresenter.stage(data: Data([1, 2, 3]), filename: "first.png"))
        let late = try XCTUnwrap(MediaPreviewPresenter.stage(data: Data([4]), filename: "late.png"))
        let (gate, _) = AsyncStream<Void>.makeStream()
        let items = [
            ImageGalleryItem(id: "first", title: "first.png") {
                .file(ImageGalleryFile(url: first.file, ownedDirectory: first.directory))
            },
            // Still arriving when the viewer closes: it ends with the close.
            ImageGalleryItem(id: "late", title: "late.png") {
                for await _ in gate {}
                return .file(ImageGalleryFile(url: late.file, ownedDirectory: late.directory))
            },
        ]
        let viewer = ImageGalleryViewController(items: items, startingAt: 0, placeholder: nil)
        viewer.loadViewIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.directory.path), "the shown picture's copy stays while open")

        viewer.finish()
        for _ in 0..<40 where FileManager.default.fileExists(atPath: late.directory.path) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.directory.path), "closing removes what it fetched")
        XCTAssertFalse(FileManager.default.fileExists(atPath: late.directory.path), "and a copy that lands after the close")
    }

    /// Issue 5184: the viewer lets an iPhone turn while it's up, however
    /// often it appears, and hands it back once when it closes.
    @MainActor
    func testThePictureViewerHoldsTheTurningUntilItCloses() {
        let before = InterfaceOrientationGate.landscapeHolders
        let viewer = ImageGalleryViewController(
            items: [ImageGalleryItem(id: "a", title: "a.png") { .unavailable }], startingAt: 0, placeholder: nil)
        defer { viewer.finish() }
        viewer.beginTurning()
        viewer.beginTurning()
        XCTAssertEqual(InterfaceOrientationGate.landscapeHolders, before + 1)
        viewer.finish()
        viewer.finish()
        XCTAssertEqual(InterfaceOrientationGate.landscapeHolders, before)
        viewer.beginTurning()
        XCTAssertEqual(InterfaceOrientationGate.landscapeHolders, before, "a closed viewer holds nothing")
    }

    func testAFailedPictureIsFetchedAgainUnlessTooLarge() {
        XCTAssertTrue(ImageGallery.fetchesAgain(afterFailure: false), "a dropped connection tries again")
        XCTAssertFalse(ImageGallery.fetchesAgain(afterFailure: true), "too large stays too large")
        XCTAssertFalse(ImageGallery.fetchesAgain(afterFailure: nil), "nothing failed")
    }

    @MainActor
    func testTheTappedPictureKeepsItsOwnFetch() async {
        let listed = [ImageGalleryItem(id: "a", title: "listed") { .unavailable }]
        let tapped = ImageGalleryItem(id: "a", title: "tapped") { .tooLarge }
        let placed = ImageGallery.placing(tapped, in: listed)
        XCTAssertEqual(placed.items.first?.title, "tapped")
        guard case .tooLarge = await placed.items[0].load() else {
            return XCTFail("the row's own fetch runs")
        }
    }

    func testViewerFetchesThePageThenItsNeighbours() {
        XCTAssertEqual(ImageGallery.prefetchOrder(around: 0, count: 3), [0, 1])
        XCTAssertEqual(ImageGallery.prefetchOrder(around: 1, count: 3), [1, 2, 0])
        XCTAssertEqual(ImageGallery.prefetchOrder(around: 2, count: 3), [2, 1])
        XCTAssertEqual(ImageGallery.prefetchOrder(around: 0, count: 1), [0])
    }

    /// Copy in a picture's long-press menu puts the picture on the
    /// clipboard: PNG, JPEG and GIF as their own bytes (a GIF keeps its
    /// frames), typed by the bytes rather than a file name, any other
    /// picture as a PNG, and bytes that aren't a picture not at all.
    func testCopyKeepsCommonPicturesAndConvertsTheRest() throws {
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }.pngData())
        let kept = try XCTUnwrap(PictureClipboard.pasteboardItem(for: png))
        XCTAssertEqual(Array(kept.keys), [UTType.png.identifier])
        XCTAssertEqual(kept[UTType.png.identifier] as? Data, png)

        let jpeg = try XCTUnwrap(UIImage(data: png)?.jpegData(compressionQuality: 0.9))
        let keptJPEG = try XCTUnwrap(PictureClipboard.pasteboardItem(for: jpeg))
        XCTAssertEqual(Array(keptJPEG.keys), [UTType.jpeg.identifier])
        XCTAssertEqual(keptJPEG[UTType.jpeg.identifier] as? Data, jpeg)

        // A TIFF, which not every app pastes, goes as a PNG.
        let tiff = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(tiff, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(UIImage(data: png)?.cgImage), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let converted = try XCTUnwrap(PictureClipboard.pasteboardItem(for: tiff as Data))
        XCTAssertEqual(Array(converted.keys), [UTType.png.identifier])
        XCTAssertNotNil(UIImage(data: try XCTUnwrap(converted[UTType.png.identifier] as? Data)))

        XCTAssertNil(PictureClipboard.pasteboardItem(for: Data("not a picture".utf8)))
    }

    /// An animated GIF goes on the clipboard as its own bytes, so it keeps
    /// its frames.
    func testCopyKeepsAnAnimatedGIFsBytes() throws {
        let frame = { (color: UIColor) in
            UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
            }.cgImage
        }
        let gif = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(gif, UTType.gif.identifier as CFString, 2, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(frame(.red)), nil)
        CGImageDestinationAddImage(destination, try XCTUnwrap(frame(.blue)), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let item = try XCTUnwrap(PictureClipboard.pasteboardItem(for: gif as Data))
        XCTAssertEqual(Array(item.keys), [UTType.gif.identifier])
        XCTAssertEqual(item[UTType.gif.identifier] as? Data, gif as Data)
    }

    /// Of two copies one after another, the later one stays on the
    /// clipboard, a picture's or its description's, even when the earlier
    /// picture's fetch finishes last.
    @MainActor
    func testALaterCopyWinsOverAnEarlierPictureStillFetching() async throws {
        let picture = { (side: CGFloat) in
            UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
                UIColor.green.setFill()
                context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            }
        }
        // Set by the item's load and read by the test, both on the main
        // actor (the copy's Task and this test are @MainActor).
        final class Gate: @unchecked Sendable { var release: CheckedContinuation<Void, Never>? }
        // Throws when the copy never starts fetching, so the test fails
        // rather than waiting on a copy that will never finish.
        func opened(_ gate: Gate) async throws {
            for _ in 0..<1_000 where gate.release == nil { await Task.yield() }
            _ = try XCTUnwrap(gate.release, "the copy never started fetching")
        }
        func slowItem(_ gate: Gate, fetching file: ImageGalleryFile? = nil) -> ImageGalleryItem {
            ImageGalleryItem(id: "slow", title: "slow") {
                await withCheckedContinuation { gate.release = $0 }
                return file.map { .file($0) } ?? .unavailable
            }
        }

        // Clears only, never reading what was there: a read of the
        // simulator's clipboard can block (see ComposerPasteTextViewTests).
        UIPasteboard.general.items = []
        defer { UIPasteboard.general.items = [] }

        // A description copied while a picture is still fetching stays.
        let first = Gate()
        let slow = PictureClipboard.copy(slowItem(first), shown: picture(2))
        try await opened(first)
        PictureClipboard.copyDescription("A dog on a beach")
        first.release?.resume()
        await slow.value
        XCTAssertEqual(UIPasteboard.general.string, "A dog on a beach")

        // A later picture stays over an earlier one whose fetch ends last.
        let second = Gate()
        let earlier = PictureClipboard.copy(slowItem(second), shown: picture(2))
        try await opened(second)
        await PictureClipboard.copy(nil, shown: picture(3)).value
        second.release?.resume()
        await earlier.value
        let pasted = try XCTUnwrap(UIPasteboard.general.image)
        XCTAssertEqual(pasted.size.width * pasted.scale, picture(3).size.width * picture(3).scale, accuracy: 0.5)

        // An earlier copy whose original arrives after a later copy leaves
        // the clipboard alone and removes the file it was handed.
        let owned = FileManager.default.temporaryDirectory
            .appendingPathComponent("picture-copy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: owned, withIntermediateDirectories: true)
        let original = owned.appendingPathComponent("original.png")
        try XCTUnwrap(picture(4).pngData()).write(to: original)
        let third = Gate()
        let stale = PictureClipboard.copy(
            slowItem(third, fetching: ImageGalleryFile(url: original, ownedDirectory: owned)),
            shown: picture(2)
        )
        try await opened(third)
        PictureClipboard.copyDescription("A cat on a sofa")
        third.release?.resume()
        await stale.value
        XCTAssertEqual(UIPasteboard.general.string, "A cat on a sofa")
        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
    }
}
