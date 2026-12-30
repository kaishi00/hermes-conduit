//
//  CarPlayVoiceTests.swift
//  Conduit
//
//  CarPlay Voice V1: scene manifest regression, state mapping, template
//  shape, duplicate-suppression, same-instance guarantees, surface-activity
//  lifecycle (phone background vs CarPlay), attach-without-restart, the
//  authoritative End teardown, re-listen with Continuous Conversation OFF,
//  unavailability fail-closed behavior, and stale-generation fencing.
//
//  No CarPlay hardware is involved: the coordinator is exercised through the
//  CarPlayInterfacing seam and a state-activator recorder; only plain
//  CarPlay value/container objects are constructed.
//

import AVFAudio
import CarPlay
import XCTest
@testable import Conduit

// MARK: - Scene manifest regression

@MainActor
final class CarPlaySceneManifestTests: XCTestCase {
    private var sceneManifest: [String: Any] {
        Bundle.main.infoDictionary?["UIApplicationSceneManifest"] as? [String: Any] ?? [:]
    }

    func testSupportsMultipleScenesEnabledForPhoneAndCarPlayCoexistence() {
        // UIKit creates the phone UIWindow scene AND the connected
        // CPTemplateApplicationScene concurrently, so multiple-scene support
        // must be enabled. The foreground role stays single-window through
        // SwiftUI's singleton `Window` scene (not WindowGroup), so this is
        // never an iPad multi-window product. These plist assertions pin the
        // supported CONFIGURATION only — runtime coexistence additionally
        // needs the CarPlay Simulator / a vehicle and stays on the physical
        // checklist.
        XCTAssertEqual(sceneManifest["UIApplicationSupportsMultipleScenes"] as? Bool, true)
    }

    func testCarPlaySceneConfigurationReferencesTemplateApplicationSceneDelegate() {
        let configurations = sceneManifest["UISceneConfigurations"] as? [String: Any]
        let carPlayConfigs = configurations?["CPTemplateApplicationSceneSessionRoleApplication"] as? [[String: Any]]
        XCTAssertEqual(carPlayConfigs?.count, 1, "exactly one CarPlay scene configuration")
        let config = carPlayConfigs?.first
        XCTAssertEqual(config?["UISceneConfigurationName"] as? String, "CarPlayVoice")
        XCTAssertEqual(
            config?["UISceneClassName"] as? String, "CPTemplateApplicationScene",
            "the CarPlay role pins Apple's template-application scene class explicitly"
        )
        let delegateName = config?["UISceneDelegateClassName"] as? String
        XCTAssertTrue(
            delegateName?.hasSuffix(".CarPlayVoiceSceneDelegate") == true,
            "the delegate class name must use the product module namespace"
        )
        let delegateClass = delegateName.flatMap(NSClassFromString)
        XCTAssertTrue(
            delegateClass === CarPlayVoiceSceneDelegate.self,
            "the manifest-declared delegate must resolve to CarPlayVoiceSceneDelegate"
        )
    }

    /// CarPlay calls the delegate by selector: a method whose Swift name
    /// only nearly matches the protocol's is never called.
    func testTheSceneDelegateAnswersCarPlaysConnectAndDisconnectSelectors() {
        let delegate = CarPlayVoiceSceneDelegate()
        XCTAssertTrue(delegate.responds(to: #selector(
            CPTemplateApplicationSceneDelegate.templateApplicationScene(_:didConnect:))))
        XCTAssertTrue(delegate.responds(to: #selector(
            CPTemplateApplicationSceneDelegate.templateApplicationScene(_:didDisconnectInterfaceController:))),
            "the phone leaving the car must reach handleDisconnect")
        XCTAssertTrue(delegate.responds(to: #selector(CPInterfaceControllerDelegate.templateDidAppear(_:animated:))))
        XCTAssertTrue(delegate.responds(to: #selector(CPInterfaceControllerDelegate.templateDidDisappear(_:animated:))))
    }

    func testNoApplicationRoleSceneConfigurationIsDeclared() {
        // The phone scene stays on the SwiftUI default configuration: adding
        // one would change foreground scene behavior beyond the CarPlay role.
        let configurations = sceneManifest["UISceneConfigurations"] as? [String: Any]
        XCTAssertNil(configurations?["UIApplicationSceneSessionRoleApplication"])
        XCTAssertNil(configurations?["UISceneSessionRoleApplication"])
    }
}

// MARK: - Controller state → CarPlay state mapping

final class CarPlayVoiceStateMappingTests: XCTestCase {
    func testAllControllerStatesMapAsSpecified() {
        XCTAssertEqual(CarPlayVoiceState.map(.idle), .ready)
        XCTAssertEqual(CarPlayVoiceState.map(.listening), .listening)
        XCTAssertEqual(CarPlayVoiceState.map(.transcribing), .processing)
        XCTAssertEqual(CarPlayVoiceState.map(.thinking), .processing)
        XCTAssertEqual(CarPlayVoiceState.map(.speaking), .responding)
        XCTAssertEqual(CarPlayVoiceState.map(.muted), .responding)
        XCTAssertEqual(CarPlayVoiceState.map(.failed("anything")), .error)
    }

    func testExactlyFiveStatesWithStableIdentifiersAndSafeTitles() {
        XCTAssertEqual(CarPlayVoiceState.allCases.count, 5)
        XCTAssertEqual(
            CarPlayVoiceState.allCases.map(\.identifier),
            ["ready", "listening", "processing", "responding", "error"]
        )
        for state in CarPlayVoiceState.allCases {
            XCTAssertFalse(state.titleVariants.isEmpty)
            for title in state.titleVariants {
                // No transcript content, errors, or verbose strings leak:
                // titles are the fixed, short driver-safe strings.
                XCTAssertLessThan(title.count, 40)
            }
        }
        XCTAssertEqual(CarPlayVoiceState.ready.titleVariants, ["Ready"])
        XCTAssertEqual(CarPlayVoiceState.listening.titleVariants, ["Listening…"])
        XCTAssertEqual(CarPlayVoiceState.processing.titleVariants, ["Thinking…"])
        XCTAssertEqual(CarPlayVoiceState.responding.titleVariants, ["Responding…"])
        XCTAssertEqual(
            CarPlayVoiceState.error.titleVariants,
            ["Something went wrong. See your iPhone.", "Something went wrong"]
        )
    }

    func testFailureMessageIsDroppedByTheMapping() {
        // `.failed` carries internals (provider errors, etc.) that must never
        // reach the CarPlay display.
        let mapped = CarPlayVoiceState.map(.failed("provider websocket exploded with secret details"))
        XCTAssertEqual(mapped, .error)
        XCTAssertFalse(
            CarPlayVoiceState.error.titleVariants.contains { $0.contains("provider") },
            "the error state titles must not carry failure internals"
        )
    }
}

// MARK: - Duplicate suppression

final class CarPlayVoiceStateActivationTests: XCTestCase {
    func testDuplicateTransitionsAreSuppressed() {
        XCTAssertNil(CarPlayVoiceStateActivation.activationTarget(lastActivated: .listening, newState: .listening))
        XCTAssertEqual(
            CarPlayVoiceStateActivation.activationTarget(lastActivated: .listening, newState: .processing),
            .processing
        )
        XCTAssertEqual(CarPlayVoiceStateActivation.activationTarget(lastActivated: nil, newState: .ready), .ready)
    }

    func testMutedAndSpeakingCollapseIntoOneRespondingActivation() {
        XCTAssertNil(
            CarPlayVoiceStateActivation.activationTarget(lastActivated: .responding, newState: .responding),
            ".muted ↔ .speaking oscillation must not spam state activation"
        )
    }
}

// MARK: - Template shape

@MainActor
final class CarPlayVoiceTemplateFactoryTests: XCTestCase {
    func testTemplateHasAtMostFiveStatesWithTheExpectedIdentifiers() {
        let template = CarPlayVoiceTemplateFactory.makeTemplate(
            handlers: CarPlayVoiceActionHandlers(startListening: {}, endConversation: {})
        )
        XCTAssertLessThanOrEqual(template.voiceControlStates.count, 5, "the template's documented maximum")
        XCTAssertEqual(
            template.voiceControlStates.map(\.identifier),
            ["ready", "listening", "processing", "responding", "error"]
        )
    }

    func testStateTitlesAreDriverSafe() {
        let template = CarPlayVoiceTemplateFactory.makeTemplate(
            handlers: CarPlayVoiceActionHandlers(startListening: {}, endConversation: {})
        )
        for state in template.voiceControlStates {
            for title in state.titleVariants ?? [] {
                XCTAssertLessThanOrEqual(title.count, 40)
            }
        }
    }

    func testActionButtonsAreStateAppropriateAndAtMostTwo() throws {
        guard #available(iOS 26.4, *) else {
            throw XCTSkip("CarPlay action buttons require iOS 26.4")
        }
        let template = CarPlayVoiceTemplateFactory.makeTemplate(
            handlers: CarPlayVoiceActionHandlers(startListening: {}, endConversation: {})
        )
        let titlesByID = Dictionary(uniqueKeysWithValues: template.voiceControlStates.map { (
            $0.identifier,
            ($0.actionButtons ?? []).map { $0.title ?? "" }
        ) })
        XCTAssertLessThanOrEqual(titlesByID.values.map(\.count).max() ?? 0, 2, "the template shows at most two")
        XCTAssertEqual(titlesByID["ready"], ["Listen", "Browse"])
        XCTAssertEqual(titlesByID["error"], ["Listen", "Browse"], "Error offers Listen to retry")
        XCTAssertEqual(titlesByID["listening"], ["Mute", "End"])
        XCTAssertEqual(titlesByID["processing"], ["Mute", "End"])
        XCTAssertEqual(titlesByID["responding"], ["Stop", "End"], "one tap stops Hermes' reply")
    }

    func testTemplateIsBuiltForItsControlsAndOpensOnTheGivenState() throws {
        guard #available(iOS 26.4, *) else {
            throw XCTSkip("CarPlay action buttons require iOS 26.4")
        }
        let template = CarPlayVoiceTemplateFactory.makeTemplate(
            controls: CarPlayVoiceControls(isClassic: false, isMicrophoneMuted: true),
            presenting: .listening,
            handlers: CarPlayVoiceActionHandlers(startListening: {}, endConversation: {})
        )
        XCTAssertEqual(
            template.voiceControlStates.map(\.identifier),
            ["listening", "ready", "processing", "responding", "error"],
            "the template presents its first state, so a replacement opens where the car was"
        )
        let titlesByID = Dictionary(uniqueKeysWithValues: template.voiceControlStates.map { (
            $0.identifier,
            ($0.actionButtons ?? []).map { $0.title ?? "" }
        ) })
        XCTAssertEqual(titlesByID["ready"], ["Listen", "Browse"])
        XCTAssertEqual(titlesByID["listening"], ["Unmute", "End"])
    }

    func testButtonsForEachStateAndControls() {
        let classic = CarPlayVoiceControls(isClassic: true, isMicrophoneMuted: false)
        let liveMuted = CarPlayVoiceControls(isClassic: false, isMicrophoneMuted: true)
        XCTAssertEqual(CarPlayVoiceButton.buttons(for: .ready, controls: classic), [.listen, .home])
        XCTAssertEqual(CarPlayVoiceButton.buttons(for: .ready, controls: liveMuted), [.listen, .home])
        XCTAssertEqual(CarPlayVoiceButton.buttons(for: .error, controls: liveMuted), [.listen, .home], "Browse is how the driver leaves a failed call")
        XCTAssertEqual(CarPlayVoiceButton.buttons(for: .listening, controls: classic), [.mute, .end])
        XCTAssertEqual(CarPlayVoiceButton.buttons(for: .responding, controls: liveMuted), [.unmute, .end])
        let classicPaused = CarPlayVoiceControls(isClassic: true, isMicrophoneMuted: true)
        XCTAssertEqual(
            CarPlayVoiceButton.buttons(for: .listening, controls: classicPaused), [.resume, .end],
            "a classic microphone paused by silence offers Listen, not Unmute"
        )
        // While Hermes speaks the car's microphone is closed: Stop is the
        // one tap that matters. GPT-Live stops when the driver speaks.
        XCTAssertEqual(CarPlayVoiceButton.buttons(for: .responding, controls: classic), [.stop, .end])
        XCTAssertEqual(CarPlayVoiceButton.buttons(for: .processing, controls: classic), [.mute, .end])
        var gptLive = CarPlayVoiceControls(isClassic: false, isMicrophoneMuted: false)
        gptLive.canStopReply = false
        XCTAssertEqual(CarPlayVoiceButton.buttons(for: .responding, controls: gptLive), [.mute, .end])
        XCTAssertEqual(CarPlayVoiceButton.buttons(for: .responding, controls: classicPaused), [.resume, .end])
        XCTAssertEqual(CarPlayVoiceButton.stop.symbol, "stop.fill")
    }

    /// The agent's picture takes the orb's place in every state's icon,
    /// within the template's limits and animating as the orb does; a
    /// missing file shows the orb.
    func testTheAgentsPictureTakesTheOrbsPlace() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("atlas.png")
        let square = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400)).image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        }
        try XCTUnwrap(square.pngData()).write(to: url)
        let picture = try XCTUnwrap(CarPlayVoicePicture.at(url))
        XCTAssertNil(CarPlayVoicePicture.at(folder.appendingPathComponent("gone.png")))
        CarPlayVoiceArtwork.clearCache()
        addTeardownBlock { await MainActor.run { CarPlayVoiceArtwork.clearCache() } }

        for state in CarPlayVoiceState.allCases {
            let pictured = try XCTUnwrap(CarPlayVoiceArtwork.image(for: state, picture: picture))
            let orb = try XCTUnwrap(CarPlayVoiceArtwork.image(for: state))
            XCTAssertFalse(pictured === orb, "\(state) draws the picture")
            XCTAssertLessThanOrEqual(pictured.size.width, 150)
            XCTAssertEqual(pictured.images?.count, CarPlayVoiceArtwork.isAnimated(state) ? CarPlayVoiceArtwork.frameCount : nil)
            // The middle of the icon is the picture's colour, not the orb's.
            let still = try XCTUnwrap((pictured.images?.first ?? pictured).cgImage)
            let middle = try XCTUnwrap(pixel(of: still, atX: still.width / 2, y: still.height / 2))
            XCTAssertGreaterThan(middle.red, middle.blue, "\(state): the pink picture is in the middle")
        }
        // Kept as its middle square, at most 450 px a side.
        let kept = try XCTUnwrap(CarPlayVoiceArtwork.pictureImage(picture)?.cgImage)
        XCTAssertEqual(kept.width, kept.height, "the middle square the circle shows")
        XCTAssertLessThanOrEqual(kept.width, 450)
        let wideURL = folder.appendingPathComponent("wide.png")
        let wideFormat = UIGraphicsImageRendererFormat()
        wideFormat.scale = 1
        let wideImage = UIGraphicsImageRenderer(size: CGSize(width: 1800, height: 900), format: wideFormat).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1800, height: 900))
        }
        try XCTUnwrap(wideImage.pngData()).write(to: wideURL)
        let wide = try XCTUnwrap(CarPlayVoicePicture.at(wideURL))
        let wideKept = try XCTUnwrap(CarPlayVoiceArtwork.pictureImage(wide)?.cgImage)
        XCTAssertEqual(wideKept.width, 450)
        XCTAssertEqual(wideKept.height, 450)
        // Only the newest picture is kept: going back draws the first again.
        let firstAgain = try XCTUnwrap(CarPlayVoiceArtwork.pictureImage(picture)?.cgImage)
        XCTAssertFalse(firstAgain === kept, "another picture dropped the first one's")
        XCTAssertTrue(CarPlayVoiceArtwork.pictureImage(picture)?.cgImage === firstAgain, "the same picture is read once")
        // An icon drawn without a picture lets the kept one go too.
        XCTAssertNotNil(CarPlayVoiceArtwork.image(for: .ready))
        let afterOrb = try XCTUnwrap(CarPlayVoiceArtwork.pictureImage(picture)?.cgImage)
        XCTAssertFalse(afterOrb === firstAgain, "the orb dropped the kept picture")

        let missing = CarPlayVoicePicture(url: folder.appendingPathComponent("gone.png"), modified: nil)
        XCTAssertTrue(CarPlayVoiceArtwork.image(for: .ready, picture: missing) === CarPlayVoiceArtwork.image(for: .ready),
                      "no picture file, the orb")

        var controls = CarPlayVoiceControls.initial
        controls.picture = picture
        XCTAssertNotEqual(controls, .initial, "another picture needs a new template")
    }

    private func pixel(of image: CGImage, atX x: Int, y: Int) -> (red: Int, green: Int, blue: Int)? {
        var bytes = [UInt8](repeating: 0, count: 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
            return true
        }
        guard drawn else { return nil }
        return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
    }

    func testEveryStateHasAnIconWithinTheTemplateLimits() throws {
        for state in CarPlayVoiceState.allCases {
            let image = try XCTUnwrap(CarPlayVoiceArtwork.image(for: state), "\(state) has an icon")
            XCTAssertLessThanOrEqual(image.size.width, 150, "the template's 150 pt limit")
            XCTAssertLessThanOrEqual(image.size.height, 150)
            if CarPlayVoiceArtwork.isAnimated(state) {
                XCTAssertEqual(image.images?.count, CarPlayVoiceArtwork.frameCount, "\(state) animates")
                XCTAssertGreaterThanOrEqual(image.duration, 0.3, "the system's minimum cycle")
                XCTAssertLessThanOrEqual(image.duration, 5, "the system's maximum cycle")
            } else {
                XCTAssertNil(image.images, "\(state) is still")
            }
        }
        let template = CarPlayVoiceTemplateFactory.makeTemplate(
            handlers: CarPlayVoiceActionHandlers(startListening: {}, endConversation: {})
        )
        for voiceControlState in template.voiceControlStates {
            XCTAssertNotNil(voiceControlState.image, "\(voiceControlState.identifier) shows its icon")
        }
    }

    /// The marks, not just the canvas, fill the icon: the thinking dots
    /// span most of its width and the responding bars most of its height
    /// (they were about two thirds and a half), and the mic fills the
    /// middle (#378).
    func testStateIconMarksFillTheIcon() throws {
        let thinking = try markExtent(of: XCTUnwrap(CarPlayVoiceArtwork.image(for: .processing, includesOrb: false)))
        XCTAssertGreaterThanOrEqual(thinking.width, 0.85, "the dots span the icon")
        XCTAssertGreaterThanOrEqual(thinking.height, 0.25, "the dots are big")

        let responding = try markExtent(of: XCTUnwrap(CarPlayVoiceArtwork.image(for: .responding, includesOrb: false)))
        XCTAssertGreaterThanOrEqual(responding.width, 0.8, "the bars span the icon")
        XCTAssertGreaterThanOrEqual(responding.height, 0.8, "the tallest bar nearly fills it")

        let ready = try markExtent(of: XCTUnwrap(CarPlayVoiceArtwork.image(for: .ready, includesOrb: false)))
        XCTAssertGreaterThanOrEqual(ready.height, 0.45, "the mic fills the middle")

        let error = try markExtent(of: XCTUnwrap(CarPlayVoiceArtwork.image(for: .error, includesOrb: false)))
        XCTAssertGreaterThanOrEqual(error.width, 0.45, "the warning fills the middle")
    }

    /// The box around the solid marks of every frame (drawn without the
    /// orb behind them), as fractions of the icon's side.
    private func markExtent(of image: UIImage) throws -> CGSize {
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        var side = 0
        for frame in image.images ?? [image] {
            let cgImage = try XCTUnwrap(frame.cgImage)
            let width = cgImage.width
            let height = cgImage.height
            side = width
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(
                    data: buffer.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return false }
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            XCTAssertTrue(drawn)
            for y in 0..<height {
                for x in 0..<width where pixels[(y * width + x) * 4 + 3] > 150 {
                    minX = min(minX, x)
                    maxX = max(maxX, x)
                    minY = min(minY, y)
                    maxY = max(maxY, y)
                }
            }
        }
        guard maxX >= minX, side > 0 else { return .zero }
        return CGSize(
            width: CGFloat(maxX - minX + 1) / CGFloat(side),
            height: CGFloat(maxY - minY + 1) / CGFloat(side)
        )
    }
}

// MARK: - Browse screens, sounds and settings

// Kept in an existing test class: the hosted lane plan caps batches per lane.
@MainActor
extension CarPlayVoiceTemplateFactoryTests {
    private func session(
        _ id: String,
        title: String? = nil,
        activity: TimeInterval? = nil,
        archived: Bool = false
    ) -> SessionSummary {
        SessionSummary(
            id: id,
            storedSessionId: "stored-\(id)",
            alternateIds: [],
            title: title ?? id,
            model: "Hermes",
            updatedLabel: "now",
            lastActivityAt: activity,
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: archived,
            lineageRootId: nil
        )
    }

    func testRecentChatsAreNewestFirstWithoutArchivedRows() {
        let rows = CarPlayBrowse.recentChats(from: [
            session("old", activity: 10),
            session("undated"),
            session("archived", activity: 99, archived: true),
            session("new", activity: 20),
            session("blank", title: "  ", activity: 5),
        ])
        XCTAssertEqual(rows.map(\.sessionID), ["new", "old", "blank", "undated"])
        XCTAssertEqual(rows.last?.thread.storedSessionID, "stored-undated", "a call attaches by both ids")
        XCTAssertEqual(rows[2].title, "New Chat", "a blank title still reads as a chat")
    }

    func testChatListPutsPinnedChatsFirstWithinTheCap() {
        let sessions = (0..<20).map { session("s\($0)", activity: TimeInterval($0)) }
        let pinnedIDs: Set<String> = ["s2", "s5"]
        let list = CarPlayBrowse.chatList(from: sessions, isPinned: { pinnedIDs.contains($0.id) })
        XCTAssertEqual(list.pinned.map(\.sessionID), ["s5", "s2"], "pinned chats, newest first")
        XCTAssertEqual(list.recent.first?.sessionID, "s19")
        XCTAssertFalse(list.recent.contains { pinnedIDs.contains($0.sessionID) }, "a pinned chat is listed once")
        XCTAssertEqual(list.pinned.count + list.recent.count, CarPlayBrowse.maximumChats)
    }

    func testChatListPinnedChatsFollowThePhonesOrder() {
        let sessions = (0..<5).map { session("s\($0)", activity: TimeInterval($0)) }
        let pinnedIDs: Set<String> = ["s1", "s2", "s4"]
        let list = CarPlayBrowse.chatList(
            from: sessions,
            isPinned: { pinnedIDs.contains($0.id) },
            arrangePinned: { rows in
                PinnedChatOrder.arrange(rows, profile: { _ in "default" }, ids: { [$0.id] }, order: { _ in ["s1", "s4"] })
            }
        )
        XCTAssertEqual(list.pinned.map(\.sessionID), ["s2", "s1", "s4"], "issue 1354: a chat the order doesn't name leads")
        XCTAssertEqual(list.recent.map(\.sessionID), ["s3", "s0"])
    }

    func testChatListOpensWithNewVoiceChat() throws {
        var newChats = 0
        var opened: [String] = []
        let list = CarPlayChatList(
            pinned: [CarPlayChatRow(sessionID: "p", storedSessionID: nil, title: "Pinned chat", detail: "")],
            recent: [CarPlayChatRow(sessionID: "r", storedSessionID: nil, title: "Recent chat", detail: "now")]
        )
        let sections = CarPlayBrowseTemplateFactory.chatSections(
            chats: list,
            handlers: CarPlayBrowseHandlers(openChat: { opened.append($0.sessionID) }, newVoiceChat: { newChats += 1 })
        )
        XCTAssertEqual(sections.map(\.header), [nil, "Pinned", "Recent"])
        let first = try XCTUnwrap(sections[0].items.first as? CPListItem)
        XCTAssertEqual(first.text, "New voice chat")
        first.handler?(first, {})
        XCTAssertEqual(newChats, 1)
        let pinned = try XCTUnwrap(sections[1].items.first as? CPListItem)
        pinned.handler?(pinned, {})
        XCTAssertEqual(opened, ["p"])
    }

    func testRecentChatsAreCapped() {
        let sessions = (0..<30).map { session("s\($0)", activity: TimeInterval($0)) }
        XCTAssertEqual(CarPlayBrowse.recentChats(from: sessions).count, CarPlayBrowse.maximumChats)
    }

    func testJobRowsSayWhereEachJobIsAndOnlySettledOnesReplay() {
        let running = VoiceBackgroundJob(id: UUID(), title: "Check the server", instructions: "x", status: .running, startedAt: Date(timeIntervalSince1970: 1))
        let done = VoiceBackgroundJob(id: UUID(), title: "Review the PR", instructions: "y", status: .finished, startedAt: Date(timeIntervalSince1970: 2))
        let rows = CarPlayBrowse.jobRows(from: [running, done])
        XCTAssertEqual(rows.map(\.title), ["Review the PR", "Check the server"], "newest first")
        XCTAssertEqual(rows.map(\.status), ["Done", "Running"])
        XCTAssertEqual(rows.map(\.canReplay), [true, false])
    }

    func testAgentsOfEveryCombinedDashboardAreOfferedAndOnlyOneOnScreenIsSelected() {
        // Another dashboard's agent's mode, as saved there, marks the
        // voice list's row it is.
        for choice in VoiceModeChoice.allCases {
            XCTAssertEqual(CarPlayVoiceMode(choice).choice, choice)
        }
        let mac = UUID()
        let one = [CarPlayAgent(dashboardID: nil, profile: "default")]
        XCTAssertTrue(CarPlayBrowse.agentRows(agents: one, active: "default", displayName: { $0.profile }).isEmpty)
        let agents = one + [CarPlayAgent(dashboardID: mac, profile: "default"), CarPlayAgent(dashboardID: mac, profile: "atlas")]
        let rows = CarPlayBrowse.agentRows(agents: agents, active: "default") {
            $0.dashboardID == nil ? $0.profile : "\($0.profile) · Mac"
        }
        XCTAssertEqual(rows, [
            CarPlayOptionRow(title: "default", isSelected: true),
            CarPlayOptionRow(title: "default · Mac", isSelected: false),
            CarPlayOptionRow(title: "atlas · Mac", isSelected: false),
        ], "another dashboard's default isn't the one in use")
        // Another dashboard's agent the car calls in place is the one marked.
        let picked = CarPlayBrowse.agentRows(agents: agents, active: "default", picked: agents[2]) { $0.profile }
        XCTAssertEqual(picked.map(\.isSelected), [false, false, true])
    }

    func testTheVoiceTabsAgentRowsWearTheirPictures() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("atlas.png")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400), format: format).image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        }.pngData()).write(to: url)
        let picture = try XCTUnwrap(CarPlayVoicePicture.at(url))
        CarPlayVoiceArtwork.clearCache()
        addTeardownBlock { await MainActor.run { CarPlayVoiceArtwork.clearCache() } }

        let agents = [CarPlayAgent(dashboardID: nil, profile: "default"), CarPlayAgent(dashboardID: nil, profile: "atlas")]
        let rows = CarPlayBrowse.agentRows(
            agents: agents,
            active: "default",
            displayName: { $0.profile },
            picture: { $0.profile == "atlas" ? picture : nil }
        )
        XCTAssertEqual(rows.map(\.picture), [nil, picture])

        let round = try XCTUnwrap(CarPlayVoiceArtwork.listPicture(picture))
        XCTAssertEqual(round.size, CGSize(width: CarPlayVoiceArtwork.listSide, height: CarPlayVoiceArtwork.listSide))
        XCTAssertTrue(CarPlayVoiceArtwork.listPicture(picture) === round, "read once while it's listed")
        // The voice screen's one picture is kept apart from the list's.
        let voicePicture = try XCTUnwrap(CarPlayVoiceArtwork.pictureImage(picture))
        XCTAssertTrue(CarPlayVoiceArtwork.listPicture(picture) === round)
        XCTAssertTrue(CarPlayVoiceArtwork.pictureImage(picture) === voicePicture)

        let sections = CarPlayBrowseTemplateFactory.voiceSections(modes: [], agents: rows, handlers: CarPlayBrowseHandlers())
        let items = try XCTUnwrap(sections.last?.items as? [CPListItem])
        XCTAssertEqual(items.map(\.text), ["default", "atlas"])
        // CarPlay keeps its own copy of a row's image: read its middle.
        func middleIsPink(_ image: UIImage?) -> Bool {
            guard let image else { return false }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            var pixel = [UInt8](repeating: 0, count: 4)
            let dot = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1), format: format).image { _ in
                image.draw(at: CGPoint(x: -image.size.width / 2, y: -image.size.height / 2))
            }
            guard let cg = dot.cgImage,
                  let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return pixel[0] > 200 && pixel[1] < 120 && pixel[3] > 200
        }
        XCTAssertTrue(middleIsPink(round), "the circle is atlas's picture")
        XCTAssertTrue(middleIsPink(items[1].image), "atlas's row shows atlas")
        XCTAssertFalse(middleIsPink(items[0].image), "no picture, the person symbol")
        XCTAssertNotNil(items[0].image)

        let missing = CarPlayVoicePicture(url: folder.appendingPathComponent("gone.png"), modified: nil)
        XCTAssertNil(CarPlayVoiceArtwork.listPicture(missing), "no file, the person symbol")
    }

    func testAVoiceTabRowsPictureIsReadAgainWhenItsFileChanges() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("atlas.png")
        func write(_ color: UIColor, modified: Date) throws -> CarPlayVoicePicture {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200), format: format).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
            }.pngData()).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            return try XCTUnwrap(CarPlayVoicePicture.at(url))
        }
        CarPlayVoiceArtwork.clearCache()
        addTeardownBlock { await MainActor.run { CarPlayVoiceArtwork.clearCache() } }
        let first = try write(.systemPink, modified: Date(timeIntervalSince1970: 1_800_000_000))
        let before = try XCTUnwrap(CarPlayVoiceArtwork.listPicture(first))
        let second = try write(.systemBlue, modified: Date(timeIntervalSince1970: 1_800_000_100))
        XCTAssertNotEqual(first, second, "the same file at a new date is a new picture")
        let after = try XCTUnwrap(CarPlayVoiceArtwork.listPicture(second))
        XCTAssertFalse(after === before, "the changed file is read again")
        XCTAssertTrue(CarPlayVoiceArtwork.listPicture(second) === after)
    }

    func testModeRowsMarkTheCurrentMode() {
        let rows = CarPlayBrowse.modeRows(current: .gptLive)
        XCTAssertEqual(rows.count, CarPlayVoiceMode.all.count)
        XCTAssertEqual(rows.filter(\.isSelected).map(\.title), ["GPT-Live"])
    }

    func testTalkTabOffersNewChatTheChatListenContinuesAndShortcuts() throws {
        var newChats = 0
        var opened: [String] = []
        var ran: [String] = []
        let handlers = CarPlayBrowseHandlers(
            openChat: { opened.append($0.sessionID) },
            newVoiceChat: { newChats += 1 },
            runShortcut: { ran.append($0.title) }
        )
        let empty = CarPlayBrowseTemplateFactory.talkSections(continuing: nil, shortcuts: [], handlers: handlers)
        XCTAssertEqual(empty.map(\.header), [nil, "Shortcuts"])
        XCTAssertEqual(empty[0].items.count, 1, "no chat to continue")
        let hint = try XCTUnwrap(empty[1].items.first as? CPListItem)
        XCTAssertEqual(hint.text, "No shortcuts yet")
        XCTAssertFalse(hint.isEnabled, "the hint says where to add them and does nothing")

        let chat = CarPlayChatRow(sessionID: "c", storedSessionID: nil, title: "Trip plan", detail: "")
        let full = CarPlayBrowseTemplateFactory.talkSections(
            continuing: chat,
            shortcuts: [CarPlayShortcut(title: "Brief", prompt: "Give me my morning brief")],
            handlers: handlers
        )
        let rows = full[0].items.compactMap { $0 as? CPListItem }
        XCTAssertEqual(rows.map(\.text), ["New voice chat", "Trip plan"])
        XCTAssertEqual(rows[1].detailText, "Continue")
        rows[0].handler?(rows[0], {})
        rows[1].handler?(rows[1], {})
        let shortcut = try XCTUnwrap(full[1].items.first as? CPListItem)
        shortcut.handler?(shortcut, {})
        XCTAssertEqual(newChats, 1)
        XCTAssertEqual(opened, ["c"])
        XCTAssertEqual(ran, ["Brief"])
    }

    func testHomeHasTalkChatsJobsAndVoiceTabs() {
        let home = CarPlayBrowseTemplateFactory.homeTemplate()
        XCTAssertEqual(home.tabBar.templates.map(\.tabTitle), ["Talk", "Chats", "Jobs", "Voice"])
        for tab in CarPlayHomeTab.allCases {
            XCTAssertTrue(home.tabBar.templates[tab.rawValue] === home.list(for: tab))
        }
    }

    func testEarconsPlayOnlyForSentTurnsAndNewFailures() {
        XCTAssertEqual(CarPlayEarcon.forTransition(from: .listening, to: .processing), .sent)
        XCTAssertEqual(CarPlayEarcon.forTransition(from: .responding, to: .error), .failed)
        XCTAssertNil(CarPlayEarcon.forTransition(from: nil, to: .error), "no sound for the screen opening on Error")
        XCTAssertNil(CarPlayEarcon.forTransition(from: .ready, to: .processing), "connecting is not a sent turn")
        XCTAssertNil(CarPlayEarcon.forTransition(from: .processing, to: .responding))
    }

    func testEarconAudioIsAPlayableWave() throws {
        let data = CarPlayEarconPlayer.wav(for: .sent)
        XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertNoThrow(try AVAudioPlayer(data: data))
    }

    func testASynthesizedRestIsSilentAndTimed() {
        let data = SynthesizedTone.wav(notes: [(0, 0.5)])
        let samples = data.dropFirst(44)
        XCTAssertEqual(samples.count, Int(SynthesizedTone.sampleRate * 0.5) * 2, "16-bit mono, half a second")
        XCTAssertTrue(samples.allSatisfy { $0 == 0 }, "A rest plays nothing")
    }

    func testShortcutsAreTrimmedCappedAndSaved() throws {
        let defaults = makeScratchDefaults("CarPlayShortcutTests")
        let preferences = CarPlayPreferences(defaults: defaults)
        XCTAssertTrue(preferences.playsSounds, "sounds are on by default")
        XCTAssertFalse(preferences.choosesChatFirst, "CarPlay opens on the voice screen by default")

        XCTAssertFalse(preferences.save(CarPlayShortcut(title: "  ", prompt: "x")), "a blank name is refused")
        XCTAssertTrue(preferences.save(CarPlayShortcut(title: " Brief ", prompt: " Morning brief ")))
        XCTAssertEqual(preferences.shortcuts.first?.title, "Brief")
        for index in 1..<CarPlayPreferences.maximumShortcuts {
            XCTAssertTrue(preferences.save(CarPlayShortcut(title: "S\(index)", prompt: "p")))
        }
        XCTAssertFalse(preferences.save(CarPlayShortcut(title: "Ninth", prompt: "p")), "CarPlay's grid holds eight")
        preferences.setPlaysSounds(false)
        preferences.setChoosesChatFirst(true)

        let reloaded = CarPlayPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.shortcuts.count, CarPlayPreferences.maximumShortcuts)
        XCTAssertFalse(reloaded.playsSounds)
        XCTAssertTrue(reloaded.choosesChatFirst)
    }
}

// MARK: - CarPlay look: titles, icons, marker, orb scale

@MainActor
extension CarPlayVoiceTemplateFactoryTests {
    private func row(_ id: String, source: SessionSource = .chat, activity: TimeInterval) -> SessionSummary {
        SessionSummary(
            id: id,
            storedSessionId: "stored-\(id)",
            alternateIds: [],
            title: id,
            model: "Hermes",
            updatedLabel: "now",
            lastActivityAt: activity,
            profile: "default",
            source: source,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
    }

    /// Issue 5637: Listening with the microphone off says which it is.
    func testListeningWithTheMicrophoneOffSaysSo() {
        var controls = CarPlayVoiceControls(isClassic: false, isMicrophoneMuted: true)
        XCTAssertEqual(CarPlayVoiceState.listening.titleVariants(controls: controls), ["Muted"])
        XCTAssertEqual(CarPlayVoiceState.responding.titleVariants(controls: controls), ["Responding…"])
        controls.isClassic = true
        XCTAssertEqual(CarPlayVoiceState.listening.titleVariants(controls: controls), ["Paused"])
        controls.chatTitle = "Furina · Eric"
        controls.guest = CarPlayGuestTexts()
        XCTAssertEqual(CarPlayVoiceState.listening.titleVariants(controls: controls), ["Paused · Furina · Eric", "Paused"])
        controls.isMicrophoneMuted = false
        XCTAssertEqual(CarPlayVoiceState.listening.titleVariants(controls: controls).last, "Listening…")
    }

    func testReadyNamesTheChatListenTalksIn() {
        var controls = CarPlayVoiceControls(isClassic: true, isMicrophoneMuted: false)
        XCTAssertEqual(CarPlayVoiceState.ready.titleVariants(controls: controls), ["Ready"])
        controls.chatTitle = "Trip planning"
        XCTAssertEqual(
            CarPlayVoiceState.ready.titleVariants(controls: controls),
            ["Ready · Trip planning", "Ready"],
            "the plain title stays as the short variant"
        )
        XCTAssertEqual(CarPlayVoiceState.listening.titleVariants(controls: controls), ["Listening…"])
        controls.chatTitle = String(repeating: "Long trip planning ", count: 5)
        let long = CarPlayVoiceState.ready.titleVariants(controls: controls)[0]
        XCTAssertLessThanOrEqual(long.count, 40, "driver-safe, like every other title")
        XCTAssertTrue(long.hasSuffix("…"))
        controls.errorIssue = .voiceOff
        XCTAssertEqual(
            CarPlayVoiceState.error.titleVariants(controls: controls),
            VoiceSetupIssue.voiceOff.carPlayTitleVariants
        )
    }

    func testChatRowsShowWhatKindOfChatTheyAre() {
        let list = CarPlayBrowse.chatList(
            from: [row("call", source: .voice, activity: 3), row("job", source: .voiceJob, activity: 2),
                   row("plain", activity: 1), row("pinned", source: .voice, activity: 4)],
            isPinned: { $0.id == "pinned" }
        )
        XCTAssertEqual(list.pinned.map(\.symbol), [CarPlayBrowse.pinSymbol], "a pin outranks the kind")
        XCTAssertEqual(list.recent.map(\.symbol), ["waveform", "checklist", CarPlayBrowse.chatSymbol])
    }

    func testTheChatListMarksTheChatListenTalksIn() throws {
        let list = CarPlayChatList(
            pinned: [],
            recent: [
                CarPlayChatRow(sessionID: "a", storedSessionID: "stored-a", title: "A", detail: ""),
                CarPlayChatRow(sessionID: "b", storedSessionID: nil, title: "B", detail: ""),
            ]
        )
        let sections = CarPlayBrowseTemplateFactory.chatSections(
            chats: list,
            attachedChatID: "stored-a",
            handlers: CarPlayBrowseHandlers()
        )
        let items = try XCTUnwrap(sections.last?.items as? [CPListItem])
        XCTAssertEqual(items.map(\.isPlaying), [true, false], "matched by either id")
        XCTAssertNotNil(items.first?.image)
    }

    func testIconsFollowTheCarsAppearance() throws {
        let saved = CarPlayBrowseTemplateFactory.carStyle
        defer { CarPlayBrowseTemplateFactory.carStyle = saved }

        CarPlayBrowseTemplateFactory.carStyle = .unspecified
        let fallback = CarPlayBrowseTemplateFactory.symbolImage(CarPlayBrowse.chatSymbol)
        XCTAssertEqual(fallback.renderingMode, .alwaysOriginal, "never the template CarPlay draws black")
        let asset = try XCTUnwrap(fallback.imageAsset)
        XCTAssertGreaterThan(try inkBrightness(asset.image(with: UITraitCollection(userInterfaceStyle: .dark))), 0.9)
        XCTAssertLessThan(try inkBrightness(asset.image(with: UITraitCollection(userInterfaceStyle: .light))), 0.1)
        XCTAssertGreaterThan(try inkBrightness(fallback), 0.9, "white until the car says it is light")

        CarPlayBrowseTemplateFactory.carStyle = .light
        XCTAssertLessThan(try inkBrightness(CarPlayBrowseTemplateFactory.symbolImage(CarPlayBrowse.chatSymbol)), 0.1)
    }

    /// The red level of the most opaque pixel an icon draws; the icons are
    /// black or white, so that is their brightness.
    private func inkBrightness(_ image: UIImage) throws -> CGFloat {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 32, height: 32)
        let drawn = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        let cgImage = try XCTUnwrap(drawn.cgImage)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(cgImage, in: CGRect(origin: .zero, size: size))
        let data = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
        var best = (alpha: 0, brightness: CGFloat(-1))
        for pixel in 0..<(32 * 32) {
            let alpha = Int(data[pixel * 4 + 3])
            guard alpha > best.alpha else { continue }
            let red = CGFloat(data[pixel * 4]) / CGFloat(alpha)
            best = (alpha, red)
        }
        XCTAssertGreaterThan(best.alpha, 0, "the icon drew nothing")
        return best.brightness
    }

    func testJobsAndModesHaveIcons() {
        XCTAssertEqual(CarPlayBrowse.statusSymbol(.finished), "checkmark.circle.fill")
        XCTAssertEqual(CarPlayBrowse.statusSymbol(.failed("x")), "exclamationmark.triangle.fill")
        XCTAssertEqual(Set(CarPlayVoiceMode.all.map(\.symbol)).count, CarPlayVoiceMode.all.count, "each mode has its own icon")
    }

    func testIconsAreDrawnAtTheCarsScale() throws {
        XCTAssertEqual(CarPlayVoiceArtwork.clampedScale(0), CarPlayVoiceArtwork.defaultScale)
        XCTAssertEqual(CarPlayVoiceArtwork.clampedScale(1), 2, "CarPlay screens are 2x or 3x")
        XCTAssertEqual(CarPlayVoiceArtwork.clampedScale(3), 3)
        XCTAssertEqual(CarPlayVoiceArtwork.clampedScale(4), 3, "the guide's 450 px limit")
        let sharp = try XCTUnwrap(CarPlayVoiceArtwork.image(for: .ready, scale: 3))
        XCTAssertEqual(sharp.scale, 3)
        XCTAssertEqual(sharp.size.width, CarPlayVoiceArtwork.side)
        let orb = try XCTUnwrap(CarPlayVoiceArtwork.image(for: .ready)?.cgImage)
        XCTAssertEqual(orb.width, Int(CarPlayVoiceArtwork.side * CarPlayVoiceArtwork.defaultScale))
    }
}

// MARK: - Process-wide AppState registry (same-instance invariant)

@MainActor
final class AppStateRuntimeRegistryTests: XCTestCase {
    override func setUp() {
        super.setUp()
        AppStateRuntimeRegistry.shared.resetForTesting()
    }

    override func tearDown() {
        AppStateRuntimeRegistry.shared.resetForTesting()
        super.tearDown()
    }

    func testRegistryReturnsOneInstanceAcrossAccesses() {
        let first = AppStateRuntimeRegistry.shared.appState
        let second = AppStateRuntimeRegistry.shared.appState
        XCTAssertTrue(first === second, "the process has exactly one AppState")
    }

    func testCarPlayFirstLaunchOrderBindsTheSameInstanceAsThePhoneSurface() {
        // Simulated ordering: the CarPlay scene connects before any phone
        // scene renders, so the registry creates the instance; the SwiftUI
        // @StateObject autoclosure then adopts the same one.
        let carPlayResolved = AppStateRuntimeRegistry.shared.appState
        let phoneAdopted = AppStateRuntimeRegistry.shared.appState
        XCTAssertTrue(carPlayResolved === phoneAdopted)
    }

    func testCarPlayCoordinatorBindsTheRegistryInstance() {
        let spy = InterfacingSpy()
        let coordinator = CarPlayVoiceCoordinator()
        coordinator.appStateProvider = { AppStateRuntimeRegistry.shared.appState }
        coordinator.autoEstablishOnConnect = false
        coordinator.handleConnect(spy)
        XCTAssertTrue(coordinator.lastBoundAppState === AppStateRuntimeRegistry.shared.appState)
        coordinator.handleDisconnect()
    }
}

// MARK: - Presentation drain helper

@MainActor
extension CarPlayVoiceCoordinator {
    /// The install completion reaches presentation through a MainActor Task
    /// hop; this bounded drain lets tests await that hop deterministically.
    func waitForPresentation(budget: Int = 50) async {
        for _ in 0..<budget where !isTemplatePresented {
            await Task.yield()
        }
    }

    /// The voice screen is put away and the home shows its Chats tab.
    var showsChatsTab: Bool { isBrowsing && selectedTab == .chats }
}

// MARK: - Interfacing seam

@MainActor
final class InterfacingSpy: CarPlayInterfacing {
    /// Every root template set, voice templates and the home's tab bar.
    private(set) var rootTemplates: [CPTemplate] = []
    /// Voice templates made the root, in order.
    private(set) var voiceRootCount = 0
    private(set) var voiceRoots: [CPTemplate] = []
    /// Current navigation stack (root first, top last), mirroring `CPInterfaceController.templates`.
    private(set) var templates: [CPTemplate] = []
    /// Times the home's tab bar was made the root (the voice screen put away).
    private(set) var homeRootCount = 0
    /// When false, voice templates' `setRootTemplate` completions are PARKED
    /// instead of invoked; tests flush them via `completeParkedInstall` to
    /// control the presentation timing. The home's completes at once.
    var completesImmediately = true
    /// When false, the home's `setRootTemplate` reports a failure.
    var homeRootSucceeds = true
    private var parkedCompletions: [((Bool, (any Error)?) -> Void)?] = []

    func setRootTemplate(
        _ rootTemplate: CPTemplate,
        animated: Bool,
        completion: ((Bool, (any Error)?) -> Void)?
    ) {
        rootTemplates.append(rootTemplate)
        templates = [rootTemplate]
        guard rootTemplate is CPVoiceControlTemplate else {
            homeRootCount += 1
            completion?(homeRootSucceeds, nil)
            return
        }
        voiceRootCount += 1
        voiceRoots.append(rootTemplate)
        if completesImmediately {
            completion?(true, nil)
        } else {
            parkedCompletions.append(completion)
        }
    }

    /// Simulates CarPlay removing a template from the interface stack.
    func simulateTemplateRemovedFromStack(_ template: CPTemplate) {
        templates.removeAll { $0 === template }
    }

    var parkedInstallCount: Int { parkedCompletions.count }

    func completeParkedInstall(success: Bool = true, error: (any Error)? = nil) {
        let completions = parkedCompletions
        parkedCompletions.removeAll()
        completions.forEach { $0?(success, error) }
    }
}

// MARK: - Coordinator + AppState lifecycle

@MainActor
final class CarPlayVoiceCoordinatorTests: XCTestCase {
    @MainActor
    struct Harness {
        let appState: AppState
        let controller: VoiceConversationController
        let capture: MockCapture
        let gateway: MockGateway
        let submits: SubmitSpy
        let spy: InterfacingSpy
        let coordinator: CarPlayVoiceCoordinator
        let defaults: UserDefaults
        let defaultsSuiteName: String
        let activatorBox: CarPlayVoiceCoordinatorTests.ActivationRecorder

        var activations: [CarPlayVoiceState] { activatorBox.states }

        func openVoice(session: String) {
            appState.activeSessionId = session
            appState.showVoiceSheet = true
            controller.beginVoiceTurn(sessionID: session)
            appState.voiceControllerSessionProfile = appState.activeProfile
        }
    }

    final class ActivationRecorder {
        var states: [CarPlayVoiceState] = []
    }

    private func makeHarness(
        connected: Bool = true,
        continuousConversation: Bool = true,
        routePolicy: VoiceBargeInRoutePolicy = .fullDuplex
    ) -> Harness {
        let harness = Self.makeSharedHarness(
            connected: connected,
            continuousConversation: continuousConversation,
            routePolicy: routePolicy
        )
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        return harness
    }

    /// Harness factory shared with other test classes. Cleanup of the
    /// UserDefaults suite is the CALLER's responsibility (the instance
    /// wrapper registers an XCTest teardown).
    static func makeSharedHarness(
        connected: Bool = true,
        continuousConversation: Bool = true,
        routePolicy: VoiceBargeInRoutePolicy = .fullDuplex
    ) -> Harness {
        let suite = "CarPlayVoiceTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            fatalError("Failed to create test UserDefaults suite")
        }
        defaults.set("default", forKey: "conduit.activeProfile")
        defaults.set(true, forKey: "conduit.voice.enabled.v1.https://example.com.default")
        if !continuousConversation {
            var preferences = VoiceProfilePreferences()
            preferences.continuousConversation = false
            if let data = try? JSONEncoder().encode(preferences) {
                defaults.set(data, forKey: "conduit.voice.preferences.v1.https://example.com.default")
            }
        }

        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.voiceCapabilityRequesterForTesting = ImmediateVoiceConfigRequester(mode: .fullSupport)
        if connected {
            appState.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
            appState.showLogin = false
            appState.isConnected = true
        }
        appState.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: "https://example.com"),
            snapshot: VoiceCapabilitySnapshot(
                isGatewayConnected: true,
                supportsTranscription: true,
                supportsSpeech: true,
                unavailableReason: nil
            ),
            isVoiceEnabled: true
        )

        let capture = MockCapture(permissionGranted: true)
        let gateway = MockGateway(transcript: "Question", startsPlaybackOnOpen: true)
        let submits = SubmitSpy()
        let controller = VoiceConversationController(
            capture: capture,
            playback: MockPlayback(),
            gateway: gateway,
            routePolicyProvider: { routePolicy },
            submit: { await submits.submit($0) },
            interrupt: { true },
            onEndConversation: { [weak appState] in appState?.closeVoiceConversation() }
        )
        appState.voiceConversationController = controller

        let spy = InterfacingSpy()
        let coordinator = CarPlayVoiceCoordinator()
        let recorder = CarPlayVoiceCoordinatorTests.ActivationRecorder()
        coordinator.appStateProvider = { appState }
        coordinator.autoEstablishOnConnect = false
        // The test host's own phone screen never decides a test.
        coordinator.phoneScreenProvider = { true }
        coordinator.stateActivator = { _, state in recorder.states.append(state) }
        // No real connection wait by default: a disconnected harness settles
        // immediately. Tests covering the wait install their own waiter.
        coordinator.connectionWaiter = { $0.isConnected }
        // The simulator's own microphone permission never decides a test.
        coordinator.setupIssueProvider = {
            CarPlayVoiceCoordinator.setupIssue(in: $0, mode: $1, isMicrophoneDenied: false)
        }

        return Harness(
            appState: appState,
            controller: controller,
            capture: capture,
            gateway: gateway,
            submits: submits,
            spy: spy,
            coordinator: coordinator,
            defaults: defaults,
            defaultsSuiteName: suite,
            activatorBox: recorder
        )
    }

    // MARK: connect

    func testConnectInstallsRootTemplateImmediatelyAndCompletesPresentation() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        XCTAssertFalse(harness.coordinator.isConnected)

        harness.coordinator.handleConnect(harness.spy)

        XCTAssertEqual(harness.spy.voiceRootCount, 1, "the root template installs before the callback returns")
        XCTAssertTrue(harness.spy.voiceRoots.first is CPVoiceControlTemplate)
        XCTAssertTrue(harness.coordinator.isConnected)
        XCTAssertTrue(harness.appState.isCarPlayVoiceSurfaceActive, "CarPlay registers as an active Voice surface")
        await harness.coordinator.waitForPresentation()
        XCTAssertTrue(harness.coordinator.isTemplatePresented, "the completion marks presentation")
        XCTAssertTrue(harness.activations.isEmpty, "the default Ready state is shown by presentation itself")
        XCTAssertEqual(harness.coordinator.lastActivatedState, .ready, "dedupe is primed against the default")
    }

    func testCarPlayFirstLaunchUsesTheRegistryAppStateWithoutAnyPhoneView() {
        AppStateRuntimeRegistry.shared.resetForTesting()
        defer { AppStateRuntimeRegistry.shared.resetForTesting() }

        let spy = InterfacingSpy()
        let coordinator = CarPlayVoiceCoordinator()
        coordinator.appStateProvider = { AppStateRuntimeRegistry.shared.appState }
        coordinator.autoEstablishOnConnect = false

        // The CarPlay scene connects with NO phone RootView having run.
        coordinator.handleConnect(spy)

        let adoptedBySwiftUI = AppStateRuntimeRegistry.shared.appState
        XCTAssertTrue(
            coordinator.lastBoundAppState === adoptedBySwiftUI,
            "the CarPlay-created AppState is the exact instance the phone surface adopts"
        )
    }

    // MARK: shared conversation / no second stack

    func testLiveVoiceConversationAttachesWithoutRestartOrTranscriptLoss() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.openVoice(session: "session-1")
        // Drive a real phone turn to audible playback (user asked, Hermes
        // answers) exactly like the suspension fixture does.
        await harness.controller.startListening()
        let start = Date()
        harness.controller.ingestAudioLevel(0.1, at: start)
        harness.controller.ingestAudioLevel(0, at: start.addingTimeInterval(1.3))
        await harness.submits.waitUntilSubmitted(1)
        XCTAssertEqual(harness.controller.state, .thinking)
        harness.controller.receiveAssistantEvent(.started(sessionID: "session-1"))
        harness.controller.receiveAssistantEvent(.delta(sessionID: "session-1", text: "Answer."))
        let speaking = await harness.controller.waitForState(.speaking)
        XCTAssertTrue(speaking, "the assistant reply is audible")
        XCTAssertEqual(harness.controller.state, .speaking)
        let sheetBefore = harness.appState.showVoiceSheet
        let autoListenBefore = harness.appState.voiceSheetShouldAutoListen
        let transcriptBefore = harness.controller.conversationTranscript

        // CarPlay connects mid-turn: attach only.
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()

        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "the live conversation is preserved")
        XCTAssertTrue(harness.controller.isGatewayAttached, "the in-place gateway is retained")
        XCTAssertEqual(
            harness.controller.conversationTranscript, transcriptBefore,
            "transcript survives the attach untouched"
        )
        XCTAssertEqual(harness.appState.showVoiceSheet, sheetBefore, "CarPlay never mutates phone presentation flags")
        XCTAssertEqual(harness.appState.voiceSheetShouldAutoListen, autoListenBefore, "attach never arms a hot mic")
        XCTAssertEqual(harness.controller.state, .speaking, "no restart of the in-flight turn")
        XCTAssertEqual(harness.activations.last, .responding, "the mid-turn state displays without any restart")
    }

    func testCarPlayConnectWithNoLiveVoicePreparesThroughTheSharedPathAndStartsListening() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "existing-session"
        harness.coordinator.handleConnect(harness.spy)
        let generation = harness.coordinator.connectionGeneration

        await harness.coordinator.establishVoice(generation: generation)
        await harness.coordinator.waitForPresentation()

        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "the shared prepare path armed the conversation")
        XCTAssertTrue(harness.controller.isGatewayAttached)
        XCTAssertEqual(harness.appState.activeSessionId, "existing-session")
        XCTAssertEqual(harness.controller.state, .listening, "the launcher tap is the listen intent")
        XCTAssertFalse(harness.appState.showVoiceSheet, "CarPlay open does not present the phone sheet")
        XCTAssertEqual(harness.activations.last, .listening)
    }

    func testCarPlayConnectContinuesTheCurrentConversationInsteadOfCreatingANewSession() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "existing-session"
        harness.coordinator.handleConnect(harness.spy)

        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)

        XCTAssertEqual(
            harness.appState.activeSessionId, "existing-session",
            "an existing session continues; no new session is created for CarPlay"
        )
    }

    // MARK: phone background vs CarPlay

    func testPhoneBackgroundWithCarPlayActiveKeepsVoiceLive() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        harness.appState.setCarPlayVoiceSurfaceActive(true)

        harness.appState.handleScenePhase(.background)

        XCTAssertTrue(harness.appState.hasActiveVoiceSurface)
        XCTAssertFalse(harness.controller.isRuntimeSuspended, "Voice stays live for CarPlay")
        XCTAssertTrue(harness.controller.hasLiveVoiceSession)
        XCTAssertNil(harness.appState.suspendedVoiceConversation, "no restoration descriptor is recorded")
        XCTAssertEqual(harness.controller.state, .listening)
    }

    func testPhoneBackgroundWithoutCarPlayStillSuspends() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()

        harness.appState.handleScenePhase(.background)

        XCTAssertTrue(harness.controller.isRuntimeSuspended, "the PR #161 path is unchanged without CarPlay")
        XCTAssertEqual(harness.appState.suspendedVoiceConversation?.sessionID, "session-1")
    }

    func testCarPlayDisconnectWithActivePhoneVoiceDoesNotTouchIt() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        // Phone foreground is the default fresh-AppState state; CarPlay
        // connected and then disconnected while the phone presents Voice.
        harness.coordinator.handleConnect(harness.spy)
        XCTAssertTrue(harness.appState.hasActiveVoiceSurface)

        harness.coordinator.handleDisconnect()

        XCTAssertFalse(harness.appState.isCarPlayVoiceSurfaceActive)
        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "the phone Voice surface still presents the conversation")
        XCTAssertFalse(harness.controller.isRuntimeSuspended)
        XCTAssertNil(harness.appState.suspendedVoiceConversation)
        XCTAssertEqual(harness.controller.state, .listening)
    }

    func testAnEndTapAfterADisconnectKeepsThePhoneConversation() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        harness.coordinator.handleConnect(harness.spy)
        harness.coordinator.handleDisconnect()

        harness.coordinator.endConversation()

        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "a stale car tap never closes the phone's conversation")
        XCTAssertEqual(harness.controller.state, .listening)
    }

    func testCarPlayOnlyDisconnectWithPhoneInactiveSuspendsAndRecordsDescriptor() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        harness.coordinator.handleConnect(harness.spy)
        // The phone goes to the background; CarPlay is the only remaining
        // surface, so the suspension is skipped and Voice stays live.
        harness.appState.handleScenePhase(.background)
        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "CarPlay kept Voice live")
        XCTAssertFalse(harness.controller.isRuntimeSuspended)

        harness.coordinator.handleDisconnect()

        XCTAssertTrue(harness.controller.isRuntimeSuspended, "no Voice surface remains: runtime released")
        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "the logical conversation is preserved for restore")
        XCTAssertEqual(harness.appState.suspendedVoiceConversation?.sessionID, "session-1")
        XCTAssertFalse(harness.appState.consumeVoiceSheetAutoListen())
    }

    func testCarPlayOnlyDisconnectWithClosedPhoneSheetStopsTheRuntime() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        // The conversation lives only on CarPlay: the phone sheet is closed.
        harness.appState.activeSessionId = "session-1"
        harness.controller.beginVoiceTurn(sessionID: "session-1")
        await harness.controller.startListening()
        harness.coordinator.handleConnect(harness.spy)
        harness.appState.handleScenePhase(.background)
        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "CarPlay kept Voice live")
        XCTAssertNil(harness.appState.suspendedVoiceConversation)

        harness.coordinator.handleDisconnect()

        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "a CarPlay-only disconnect is release, not Close")
        XCTAssertNil(harness.appState.suspendedVoiceConversation)
    }

    // MARK: controls

    func testExplicitEndConvergesOnTheAuthoritativeCloseTeardown() {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.openVoice(session: "session-1")
        harness.coordinator.handleConnect(harness.spy)

        harness.coordinator.endConversation()

        XCTAssertNil(harness.appState.suspendedVoiceConversation)
        XCTAssertFalse(harness.appState.voiceSheetShouldAutoListen)
        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "Close tears the session down")
        XCTAssertEqual(harness.controller.state, .idle)
        XCTAssertFalse(harness.appState.showVoiceSheet)
    }

    func testMuteButtonPausesTheClassicMicrophoneAndTheButtonsFollow() async {
        let harness = makeHarness()
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        harness.coordinator.handleConnect(harness.spy)
        XCTAssertEqual(harness.coordinator.controls, CarPlayVoiceControls(isClassic: true, isMicrophoneMuted: false))

        harness.coordinator.toggleMicrophone()

        XCTAssertTrue(harness.controller.isMicrophonePaused, "Mute is the same pause the phone's sheet uses")
        XCTAssertTrue(harness.coordinator.controls.isMicrophoneMuted, "the button turns into Unmute")
        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "muting never ends the conversation")
    }

    /// #361: the car keeps the buttons it was given, so Mute installs a new
    /// template built for the muted microphone instead of changing the
    /// buttons of the one on screen.
    func testMuteInstallsANewTemplateOpenOnTheShownState() async throws {
        guard #available(iOS 26.4, *) else {
            throw XCTSkip("CarPlay action buttons require iOS 26.4")
        }
        let harness = makeHarness()
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.handleControllerState(harness.controller.state)
        let shown = try XCTUnwrap(harness.coordinator.lastActivatedState)
        XCTAssertNotEqual(shown, .ready)
        let first = try XCTUnwrap(harness.spy.voiceRoots.last as? CPVoiceControlTemplate)
        let installs = harness.spy.voiceRootCount

        harness.coordinator.toggleMicrophone()
        await harness.coordinator.waitForPresentation()

        XCTAssertEqual(harness.spy.voiceRootCount, installs + 1, "new controls arrive as a new template")
        let second = try XCTUnwrap(harness.spy.voiceRoots.last as? CPVoiceControlTemplate)
        XCTAssertFalse(first === second)
        XCTAssertEqual(second.voiceControlStates.first?.identifier, shown.identifier, "it opens where the car was")
        let buttons = (second.voiceControlStates.first?.actionButtons ?? []).map { $0.title ?? "" }
        XCTAssertEqual(buttons, ["Listen", "End"], "a paused classic microphone offers Listen")
        let oldButtons = (first.voiceControlStates.first { $0.identifier == shown.identifier }?.actionButtons ?? [])
            .map { $0.title ?? "" }
        XCTAssertEqual(oldButtons, ["Mute", "End"], "the template on the car is never changed in place")
        XCTAssertTrue(harness.coordinator.isTemplatePresented)
    }

    func testAFailedReplacementKeepsTheTemplateOnTheCar() async throws {
        let harness = makeHarness()
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.handleControllerState(harness.controller.state)
        let onCar = try XCTUnwrap(harness.coordinator.template)

        harness.spy.completesImmediately = false
        harness.coordinator.toggleMicrophone()
        XCTAssertFalse(harness.coordinator.template === onCar, "a replacement is on its way")
        harness.spy.completeParkedInstall(success: false, error: URLError(.badURL))
        await harness.coordinator.waitForPresentation()

        XCTAssertTrue(harness.coordinator.template === onCar, "the template still on the car is driven again")
        XCTAssertTrue(harness.coordinator.isTemplatePresented)
        XCTAssertNotNil(harness.coordinator.lastActivatedState)
        XCTAssertFalse(harness.coordinator.didTemplateInstallFail, "the first install did not fail")
    }

    func testCarPlayOpensOnTheChatListWhenNothingIsRunning() async throws {
        let harness = makeHarness()
        let defaults = makeScratchDefaults("CarPlayChooseChat")
        let preferences = CarPlayPreferences(defaults: defaults)
        preferences.setChoosesChatFirst(true)
        harness.coordinator.preferencesProvider = { preferences }
        harness.appState.activeSessionId = "existing-session"
        harness.coordinator.handleConnect(harness.spy)

        await harness.coordinator.establishOnConnect(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()

        XCTAssertTrue(harness.coordinator.showsChatsTab, "the home opens on Chats")
        let list = try XCTUnwrap(harness.coordinator.home?.chats)
        XCTAssertEqual((list.sections.first?.items.first as? CPListItem)?.text, "New voice chat")
        XCTAssertEqual(harness.spy.homeRootCount, 1, "the voice screen is put away")
        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "Voice waits for the driver's pick")

        // Off: CarPlay starts Voice at once, as before.
        preferences.setChoosesChatFirst(false)
        harness.coordinator.handleDisconnect()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.establishOnConnect(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()
        XCTAssertFalse(harness.coordinator.isBrowsing, "no list")
        XCTAssertTrue(harness.controller.hasLiveVoiceSession)
    }

    func testAFailedVoiceScreenInstallStartsVoiceInsteadOfTheChatList() async throws {
        for listFirst in [true, false] {
            let harness = makeHarness()
            let defaults = makeScratchDefaults("CarPlayChooseChat")
            let preferences = CarPlayPreferences(defaults: defaults)
            preferences.setChoosesChatFirst(true)
            harness.coordinator.preferencesProvider = { preferences }
            harness.appState.activeSessionId = "existing-session"
            harness.spy.completesImmediately = false
            harness.coordinator.handleConnect(harness.spy)
            let generation = harness.coordinator.connectionGeneration

            // Either order: the list asked for before or after the failure.
            if listFirst {
                await harness.coordinator.establishOnConnect(generation: generation)
                XCTAssertTrue(harness.coordinator.isChatPickerPending)
            }
            harness.spy.completeParkedInstall(success: false, error: URLError(.badURL))
            await settleChats { harness.coordinator.didTemplateInstallFail }
            if !listFirst {
                await harness.coordinator.establishOnConnect(generation: generation)
            }
            await settleChats { harness.controller.hasLiveVoiceSession }

            XCTAssertFalse(harness.coordinator.isChatPickerPending, "listFirst=\(listFirst)")
            XCTAssertFalse(harness.coordinator.isBrowsing, "listFirst=\(listFirst)")
            XCTAssertTrue(harness.controller.hasLiveVoiceSession, "Voice starts as before, listFirst=\(listFirst)")
        }
    }

    func testCarPlayShowsARunningConversationInsteadOfTheChatList() async throws {
        let harness = makeHarness()
        let defaults = makeScratchDefaults("CarPlayChooseChat")
        let preferences = CarPlayPreferences(defaults: defaults)
        preferences.setChoosesChatFirst(true)
        harness.coordinator.preferencesProvider = { preferences }
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        harness.coordinator.handleConnect(harness.spy)

        await harness.coordinator.establishOnConnect(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()

        XCTAssertFalse(harness.coordinator.isBrowsing, "the conversation on the phone is shown")
        XCTAssertTrue(harness.controller.hasLiveVoiceSession)
    }

    func testListenAtReadyReopensAPausedClassicMicrophone() async {
        let harness = makeHarness(continuousConversation: false)
        harness.appState.activeSessionId = "existing-session"
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)
        harness.controller.pauseMicrophone()
        harness.controller.suspendRuntimeForLifecycle()
        XCTAssertTrue(harness.controller.isMicrophonePaused, "the pause outlives the settle to Ready")

        await harness.coordinator.performStartListeningTurn(generation: harness.coordinator.connectionGeneration)

        XCTAssertFalse(harness.controller.isMicrophonePaused, "Listen reopens the microphone instead of a silent window")
    }

    func testListenShowsErrorWhenThePausedMicrophoneCannotReopen() async {
        let harness = makeHarness(continuousConversation: false)
        harness.appState.activeSessionId = "existing-session"
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()
        harness.controller.pauseMicrophone()
        harness.capture.resumeError = URLError(.unknown)

        await harness.coordinator.performStartListeningTurn(generation: harness.coordinator.connectionGeneration)
        // The mute changes install new voice templates (#361), so Error
        // reaches the car once the latest one is up.
        for _ in 0..<200 where harness.activations.last != .error { await Task.yield() }

        XCTAssertTrue(harness.controller.isMicrophonePaused, "the microphone never reopened")
        XCTAssertEqual(harness.activations.last, .error, "never Listening with a closed microphone")
    }

    /// A phone call or Siri takes the audio and ends the conversation; when
    /// the system gives it back (the interruption ends with shouldResume)
    /// the car listens again, hands-free.
    func testTheCarListensAgainWhenAnInterruptionEndsWithShouldResume() async {
        let harness = await interruptedConversation()
        defer { harness.coordinator.handleDisconnect() }

        Self.postInterruptionEnded(shouldResume: true)

        let listening = await harness.controller.waitForState(.listening)
        XCTAssertTrue(listening, "listening again with no tap")
        XCTAssertFalse(harness.controller.failedForAudioInterruption)
    }

    /// #1145: in a call from Hermes CallKit gives the audio back with no
    /// interruption end; the car listens again on CallKit's cue.
    func testTheCarListensAgainWhenCallKitGivesAHermesCallItsAudioBack() async {
        let harness = await interruptedConversation()
        defer { harness.coordinator.handleDisconnect() }

        // Before the call's own voice runs, a conversation from before the
        // call stays as it was: listening would take the call's place.
        harness.coordinator.hermesCallVoiceRunning = { false }
        NotificationCenter.default.post(name: .hermesCallAudioActivated, object: nil)
        await Self.settle()
        XCTAssertTrue(harness.controller.failedForAudioInterruption)

        harness.coordinator.hermesCallVoiceRunning = { true }
        NotificationCenter.default.post(name: .hermesCallAudioActivated, object: nil)

        let listening = await harness.controller.waitForState(.listening)
        XCTAssertTrue(listening, "listening again with no interruption end")
        XCTAssertFalse(harness.controller.failedForAudioInterruption)
    }

    /// #1145: outside the car, a call from Hermes answered on a locked
    /// phone listens again when CallKit gives its audio back.
    func testAnAnsweredHermesCallListensAgainWhenCallKitGivesTheAudioBack() async {
        let harness = makeHarness()
        harness.appState.hermesCallPhoneOnScreen = { false }
        harness.appState.hermesCallVoiceRunning = { true }
        harness.openVoice(session: "existing-session")
        harness.appState.setNativeHermesCallAnswered(true)
        defer { harness.appState.setNativeHermesCallAnswered(false) }
        await harness.controller.startListening()
        _ = await harness.controller.waitForState(.listening)
        harness.capture.emitInterrupted()
        _ = await harness.controller.waitForFailedState()
        XCTAssertTrue(harness.controller.failedForAudioInterruption)

        harness.appState.hermesCallAudioActivated(after: .milliseconds(10))

        let listening = await harness.controller.waitForState(.listening)
        XCTAssertTrue(listening, "listening again with no tap")
        XCTAssertFalse(harness.controller.failedForAudioInterruption)
    }

    /// Without shouldResume (the other app still wants the audio), with
    /// the phone's screen showing the conversation, after End or once the
    /// car has gone, nothing listens.
    func testAnInterruptionThatEndsWithoutLeaveToResumeListensNoMore() async {
        let harness = await interruptedConversation()
        Self.postInterruptionEnded(shouldResume: false)
        await Self.settle()
        XCTAssertEqual(harness.controller.state, .failed("Audio was interrupted."))

        harness.coordinator.phoneScreenProvider = { true }
        Self.postInterruptionEnded(shouldResume: true)
        await Self.settle()
        XCTAssertEqual(harness.controller.state, .failed("Audio was interrupted."), "the phone's to restart")
        harness.coordinator.phoneScreenProvider = { false }

        harness.coordinator.handleDisconnect()
        Self.postInterruptionEnded(shouldResume: true)
        await Self.settle()
        XCTAssertNotEqual(harness.controller.state, .listening, "no car, no listening")
    }

    func testEndDuringTheWaitIsTheDriversLastWord() async {
        let harness = await interruptedConversation(delay: .milliseconds(80))
        defer { harness.coordinator.handleDisconnect() }
        Self.postInterruptionEnded(shouldResume: true)
        harness.coordinator.endTapped()
        await Self.settle()
        XCTAssertNotEqual(harness.controller.state, .listening)
    }

    /// A voice mode picked during the wait (in the car, or in the phone's
    /// settings, which leaves the interrupted conversation as it was) is
    /// the driver's choice: the resume never starts that mode's live call.
    func testAModeSwitchDuringTheWaitStartsNoLiveCall() async {
        let harness = await interruptedConversation(delay: .milliseconds(80))
        defer { harness.coordinator.handleDisconnect() }
        Self.postInterruptionEnded(shouldResume: true)
        harness.appState.setGPTLiveEnabled(true)
        await Self.settle()
        XCTAssertFalse(harness.appState.gptLiveController.isActive, "no live call the driver didn't ask for")
        XCTAssertTrue(harness.controller.failedForAudioInterruption, "the resume left it alone")
    }

    /// Listen, New Chat or a picked chat during the wait is the driver's
    /// start: the resume doesn't prepare a second conversation beside it.
    func testADriversStartDuringTheWaitIsTheOnlyOne() async {
        for start in ["listen", "newChat"] {
            let harness = await interruptedConversation(delay: .milliseconds(80))
            harness.appState.isConnected = false
            var waits = 0
            harness.coordinator.connectionWaiter = { appState in
                waits += 1
                try? await Task.sleep(for: .milliseconds(250))
                appState.isConnected = true
                return true
            }
            Self.postInterruptionEnded(shouldResume: true)
            if start == "listen" { harness.coordinator.startListeningTurn() } else { harness.coordinator.startNewChat() }
            try? await Task.sleep(for: .milliseconds(700))
            XCTAssertEqual(waits, 1, "one prepare, the driver's (\(start))")
            harness.coordinator.handleDisconnect()
        }
    }

    /// Classic voice with its output muted has no spoken reply to stop:
    /// the car keeps Mute while Hermes answers.
    func testStopIsOfferedOnlyWhileTheReplyIsSpokenAloud() async {
        let harness = makeHarness()
        defer { harness.coordinator.handleDisconnect() }
        harness.appState.activeSessionId = "existing-session"
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)
        XCTAssertTrue(harness.coordinator.controls.canStopReply)
        harness.controller.setOutputMuted(true)
        for _ in 0..<50 where harness.coordinator.controls.canStopReply { await Task.yield() }
        XCTAssertFalse(harness.coordinator.controls.canStopReply)
        XCTAssertEqual(CarPlayVoiceButton.buttons(for: .responding, controls: harness.coordinator.controls), [.mute, .end])
        harness.controller.setOutputMuted(false)
        for _ in 0..<50 where !harness.coordinator.controls.canStopReply { await Task.yield() }
        XCTAssertTrue(harness.coordinator.controls.canStopReply)
    }

    /// A conversation in the car that an interruption ended, the car's
    /// screen up and the phone's down.
    private func interruptedConversation(delay: Duration = .milliseconds(10)) async -> Harness {
        let harness = makeHarness()
        harness.coordinator.resumeAfterInterruptionDelay = delay
        harness.coordinator.phoneScreenProvider = { false }
        harness.appState.activeSessionId = "existing-session"
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()
        _ = await harness.controller.waitForState(.listening)
        harness.capture.emitInterrupted()
        _ = await harness.controller.waitForFailedState()
        XCTAssertTrue(harness.controller.failedForAudioInterruption)
        return harness
    }

    private static func postInterruptionEnded(shouldResume: Bool) {
        AudioSessionInterruption.ended(shouldResume: shouldResume).post()
    }

    /// Long enough for the resume's delay and its listening turn.
    private static func settle() async {
        try? await Task.sleep(for: .milliseconds(250))
    }

    /// Stop in the car: Hermes' spoken reply stops and the car listens, in
    /// one tap, on the car's half-duplex route (the microphone is closed
    /// while Hermes speaks) and on a route that lets the driver talk over it.
    func testStopEndsTheSpokenReplyAndListens() async {
        await assertStopListens(routePolicy: .speakerSafeHalfDuplex)
        await assertStopListens(routePolicy: .fullDuplex)
    }

    private func assertStopListens(routePolicy: VoiceBargeInRoutePolicy) async {
        let harness = makeHarness(routePolicy: routePolicy)
        defer { harness.coordinator.handleDisconnect() }
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        let start = Date()
        harness.controller.ingestAudioLevel(0.1, at: start)
        harness.controller.ingestAudioLevel(0, at: start.addingTimeInterval(1.3))
        await harness.submits.waitUntilSubmitted(1)
        harness.controller.receiveAssistantEvent(.started(sessionID: "session-1"))
        harness.controller.receiveAssistantEvent(.delta(sessionID: "session-1", text: "A long answer."))
        let speaking = await harness.controller.waitForState(.speaking)
        XCTAssertTrue(speaking)
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()
        XCTAssertEqual(harness.controller.isPlaybackCaptureSuspended, routePolicy == .speakerSafeHalfDuplex)

        harness.coordinator.stopReply()
        let listening = await harness.controller.waitForState(.listening)

        XCTAssertTrue(listening, "listening again, in one tap (\(routePolicy))")
        XCTAssertFalse(harness.controller.isPlaybackCaptureSuspended)
    }


    func testAChatThatFailsToOpenShowsError() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        let row = CarPlayChatRow(sessionID: "missing", storedSessionID: nil, title: "Chat", detail: "")

        // The harness has no client, so the open fails.
        await harness.coordinator.performOpenChat(row, generation: harness.coordinator.connectionGeneration)

        XCTAssertEqual(harness.activations.last, .error)
    }

    func testButtonsFromAnEarlierConnectionDoNothing() async {
        let harness = makeHarness()
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        harness.coordinator.handleConnect(harness.spy)
        let staleButtons = harness.coordinator.makeHandlers()
        let staleRows = harness.coordinator.makeBrowseHandlers()
        harness.coordinator.handleDisconnect()
        harness.coordinator.handleConnect(harness.spy)

        staleButtons.endConversation()
        staleButtons.showHome()
        staleButtons.toggleMicrophone()
        staleButtons.startListening()
        staleRows.selectMode(.gptLive)
        staleRows.openChat(CarPlayChatRow(sessionID: "other", storedSessionID: nil, title: "Other", detail: ""))
        await Task.yield()

        XCTAssertFalse(harness.appState.isGPTLiveEnabled, "a stale row never changes the mode")
        XCTAssertFalse(harness.coordinator.isBrowsing)
        XCTAssertEqual(harness.spy.homeRootCount, 0, "a stale button never navigates")

        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "a tap from the old template never ends the new connection's conversation")
        XCTAssertFalse(harness.controller.isMicrophonePaused, "nor mutes it")
        XCTAssertEqual(harness.controller.state, .listening)
    }

    func testNewChatClosesTheCurrentConversationAndPreparesAFreshOne() async {
        let harness = makeHarness()
        harness.openVoice(session: "session-1")
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        await harness.coordinator.performStartNewChat(generation: harness.coordinator.connectionGeneration)

        // The harness cannot create sessions, so the fresh prepare fails;
        // Listen would have re-attached session-1 instead.
        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "the current chat's conversation is not continued")
        XCTAssertEqual(harness.activations.last, .error)
    }

    func testHomeShowsOnlyOutsideAConversation() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        harness.coordinator.handleControllerState(.listening)
        harness.coordinator.showHome(tab: .jobs)
        XCTAssertFalse(harness.coordinator.isBrowsing, "the voice screen stays put while Voice runs")
        XCTAssertNil(harness.coordinator.selectedTab, "a refused Browse moves no tab underneath")
        XCTAssertEqual(harness.spy.homeRootCount, 0)

        harness.coordinator.handleControllerState(.idle)
        harness.coordinator.showHome()
        XCTAssertTrue(harness.coordinator.isBrowsing, "Ready's Browse puts the voice screen away")
        XCTAssertEqual(harness.spy.homeRootCount, 1)
        harness.coordinator.showHome()
        XCTAssertEqual(harness.spy.homeRootCount, 1, "once")
    }

    func testShowingATabSelectsIt() async throws {
        let harness = makeHarness()
        let defaults = makeScratchDefaults("CarPlayBrowse")
        let preferences = CarPlayPreferences(defaults: defaults)
        harness.coordinator.preferencesProvider = { preferences }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        XCTAssertTrue(harness.spy.rootTemplates.last is CPVoiceControlTemplate, "CarPlay opens on voice")
        var selections: [CPTemplate] = []
        harness.coordinator.tabSelector = { _, list in selections.append(list) }

        harness.coordinator.showChats()
        XCTAssertEqual(harness.coordinator.selectedTab, .chats)
        XCTAssertTrue(harness.spy.rootTemplates.last is CPTabBarTemplate, "the tabs replace the voice screen")
        let home = try XCTUnwrap(harness.coordinator.home)
        selections.removeAll()
        for tab in CarPlayHomeTab.allCases {
            harness.coordinator.showHome(tab: tab)
            XCTAssertEqual(harness.coordinator.selectedTab, tab)
            XCTAssertTrue(selections.last === home.list(for: tab), "the tabs on the car select it at once")
        }
        XCTAssertTrue(harness.coordinator.isBrowsing)
        XCTAssertEqual(harness.spy.homeRootCount, 1, "the voice screen goes away once")
    }

    /// CarPlay opens a tab bar made root on its first tab, so the tab
    /// asked for is selected once the tabs have settled, unless the driver
    /// has moved on by then.
    func testTheTabsLandOnTheTabAskedForOnceTheySettle() async throws {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.homeTabReselectDelay = .zero
        // Even a zero sleep waits on a timer, which a loaded runner can hold
        // past any number of yields (Nightly 2026-12-16): the wait ends at once.
        harness.coordinator.homeTabReselectWait = { _ in }
        var selections: [CPTemplate] = []
        harness.coordinator.tabSelector = { _, list in selections.append(list) }
        let home = try XCTUnwrap(harness.coordinator.home)

        harness.coordinator.showChats()
        for _ in 0..<200 where selections.isEmpty { await Task.yield() }
        XCTAssertEqual(selections.count, 1)
        XCTAssertTrue(selections.first === home.chats)

        // Browse lands on Talk, the tab CarPlay opens on: nothing to select.
        harness.coordinator.conversationStartingOnPhone(in: harness.appState)
        await harness.coordinator.waitForPresentation()
        selections.removeAll()
        harness.coordinator.showHome()
        XCTAssertEqual(harness.coordinator.selectedTab, .talk)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(selections.isEmpty)
    }

    /// A delayed selection left from an earlier connection never takes the
    /// new connection's: the tab asked for again is still selected, once.
    func testADelayedSelectionFromAnEarlierConnectionLeavesTheNewOnesAlone() async throws {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        // Each connection's wait ends when the test says, so no runner is
        // too slow for it (Smoke, #3510).
        var waits: [CheckedContinuation<Void, Never>] = []
        harness.coordinator.homeTabReselectWait = { _ in
            await withCheckedContinuation { waits.append($0) }
        }
        var selections: [CPTemplate] = []
        harness.coordinator.tabSelector = { _, list in selections.append(list) }
        harness.coordinator.showHome(tab: .jobs)
        for _ in 0..<200 where waits.isEmpty { await Task.yield() }
        XCTAssertEqual(waits.count, 1, "the first connection waits to select")

        harness.coordinator.handleDisconnect()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.showHome(tab: .jobs)
        for _ in 0..<200 where waits.count < 2 { await Task.yield() }
        guard waits.count == 2 else {
            // Never leave a wait hanging, nor subscript past the end.
            waits.forEach { $0.resume() }
            XCTFail("the new connection waits too, \(waits.count) waits")
            return
        }
        // A failed unwrap below still ends both waits.
        var resumed = 0
        defer { waits.dropFirst(resumed).forEach { $0.resume() } }
        let home = try XCTUnwrap(harness.coordinator.home)

        // The first connection's wait ends while the new one's goes on.
        waits[0].resume()
        resumed = 1
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(selections.isEmpty, "the earlier connection's selection never lands")

        waits[1].resume()
        resumed = 2
        for _ in 0..<200 where selections.isEmpty { await Task.yield() }
        XCTAssertEqual(selections.count, 1, "only the new connection's selection")
        XCTAssertTrue(selections.first === home.jobs)
        harness.coordinator.handleDisconnect()
    }

    /// A tab the driver picks while Conduit waits to select one wins;
    /// CarPlay opening the tabs on Talk meanwhile does not count.
    func testADriversTabPickWinsOverTheWaitingSelection() async throws {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.homeTabReselectDelay = .milliseconds(50)
        var selections: [CPTemplate] = []
        harness.coordinator.tabSelector = { _, list in selections.append(list) }
        let home = try XCTUnwrap(harness.coordinator.home)
        XCTAssertNotNil(home.tabBar.delegate, "the coordinator hears tab picks")

        harness.coordinator.showChats()
        // The tabs' completion hops to the main actor before the selection
        // waits; CarPlay's Talk report comes after it.
        for _ in 0..<50 { await Task.yield() }
        harness.coordinator.driverSelected(home.talk)
        XCTAssertEqual(harness.coordinator.selectedTab, .chats, "CarPlay landing on Talk is not a pick")
        harness.coordinator.driverSelected(home.jobs)
        XCTAssertEqual(harness.coordinator.selectedTab, .jobs)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(selections.isEmpty, "the driver's tab stays")
    }

    /// Tabs refused, then the voice screen refused on the way back: the
    /// tabs are asked for once more and the two never loop.
    func testRefusedTabsAndVoiceScreenNeverLoop() async throws {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.spy.homeRootSucceeds = false
        harness.spy.completesImmediately = false
        let homes = harness.spy.homeRootCount

        harness.coordinator.showChats()
        for _ in 0..<200 where harness.spy.parkedInstallCount == 0 { await Task.yield() }
        XCTAssertEqual(harness.spy.parkedInstallCount, 1, "the voice screen comes back")
        harness.spy.completeParkedInstall(success: false, error: URLError(.badURL))
        for _ in 0..<200 { await Task.yield() }

        XCTAssertTrue(harness.coordinator.didTemplateInstallFail)
        XCTAssertTrue(harness.coordinator.isBrowsing)
        XCTAssertEqual(harness.spy.homeRootCount, homes + 2, "the tabs once more, then nothing")
        XCTAssertEqual(harness.spy.parkedInstallCount, 0, "no further voice screen")
    }

    /// A first voice screen the car refuses leaves the tabs up, so the car
    /// is never left without a template.
    func testARefusedFirstVoiceScreenLeavesTheTabsUp() async throws {
        let harness = makeHarness()
        harness.spy.completesImmediately = false
        harness.coordinator.handleConnect(harness.spy)
        harness.spy.completeParkedInstall(success: false, error: URLError(.badURL))
        for _ in 0..<200 where !harness.coordinator.didTemplateInstallFail { await Task.yield() }

        XCTAssertTrue(harness.coordinator.isBrowsing)
        XCTAssertTrue(harness.spy.rootTemplates.last is CPTabBarTemplate)
        XCTAssertEqual(harness.coordinator.selectedTab, .talk)
    }

    /// A replacement that fails while a Browse waits for it puts the tabs
    /// up once the earlier voice screen is back.
    func testAFailedReplacementStillHonoursAWaitingBrowse() async throws {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.spy.completesImmediately = false
        var changed = harness.coordinator.controls
        changed.isMicrophoneMuted.toggle()
        harness.coordinator.updateControls(changed)
        harness.coordinator.showHome()
        XCTAssertTrue(harness.coordinator.isBrowsing)
        let homes = harness.spy.homeRootCount

        harness.spy.completeParkedInstall(success: false, error: URLError(.badURL))
        for _ in 0..<200 where harness.spy.homeRootCount == homes { await Task.yield() }

        XCTAssertEqual(harness.spy.homeRootCount, homes + 1, "the tabs replace the restored voice screen")
        XCTAssertTrue(harness.spy.rootTemplates.last is CPTabBarTemplate)
        XCTAssertFalse(harness.coordinator.isTemplatePresented)
    }

    /// Tabs the car refused to show bring the voice screen back, so the car
    /// is never left without a template.
    func testTabsThatFailToShowBringTheVoiceScreenBack() async throws {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.spy.homeRootSucceeds = false
        let installs = harness.spy.voiceRootCount

        harness.coordinator.showChats()
        for _ in 0..<200 where harness.coordinator.isBrowsing { await Task.yield() }

        XCTAssertFalse(harness.coordinator.isBrowsing)
        XCTAssertEqual(harness.spy.voiceRootCount, installs + 1, "a fresh voice screen")
        await harness.coordinator.waitForPresentation()
        XCTAssertTrue(harness.coordinator.isTemplatePresented)
    }

    func testTheHomeTabsAreKeptCurrentForTheConnection() async throws {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        XCTAssertTrue(harness.coordinator.isObservingJobs, "before any tab is opened")
        XCTAssertTrue(harness.coordinator.isObservingChats)

        harness.coordinator.showHome(tab: .jobs)
        XCTAssertTrue(harness.coordinator.isObservingJobs)
        harness.coordinator.handleDisconnect()
        XCTAssertFalse(harness.coordinator.isObservingJobs, "the car leaving ends the observations")
        XCTAssertFalse(harness.coordinator.isObservingChats)
    }

    func testAShortcutStartsItsPromptAsAVoiceJob() async {
        let harness = makeHarness()
        let fake = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600))
        harness.appState.voiceBackgroundJobSupervisor = supervisor
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        await harness.coordinator.performRunShortcut(
            CarPlayShortcut(title: "Brief", prompt: "give me my morning brief"),
            generation: harness.coordinator.connectionGeneration
        )

        XCTAssertEqual(supervisor.jobs.count, 1)
        XCTAssertTrue(fake.submissions.first?.1.hasSuffix("give me my morning brief") == true)
    }

    func testARefusedShortcutShowsErrorWithoutOpeningAConversation() async {
        let harness = makeHarness()
        let fake = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600))
        harness.appState.voiceBackgroundJobSupervisor = supervisor
        for index in 0..<VoiceBackgroundJobSupervisor.maximumActiveJobs {
            _ = await supervisor.startJob(instructions: "job \(index)")
        }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        await harness.coordinator.performRunShortcut(
            CarPlayShortcut(title: "Brief", prompt: "give me my morning brief"),
            generation: harness.coordinator.connectionGeneration
        )

        XCTAssertEqual(supervisor.jobs.count, VoiceBackgroundJobSupervisor.maximumActiveJobs, "no job was added")
        XCTAssertEqual(harness.activations.last, .error)
        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "no conversation opens for a refused job")
    }

    /// A shortcut whose job is taken back while it is still starting has no
    /// result to speak: the car says so, as for a refused one (#5516).
    func testAShortcutTakenBackAsItStartsShowsErrorWithoutOpeningAConversation() async {
        let harness = makeHarness()
        let fake = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600))
        harness.appState.voiceBackgroundJobSupervisor = supervisor
        fake.duringSubmit = { [weak supervisor] in
            guard let supervisor, let id = supervisor.jobs.first?.id else { return }
            _ = await supervisor.cancel(jobID: id)
        }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        await harness.coordinator.performRunShortcut(
            CarPlayShortcut(title: "Brief", prompt: "give me my morning brief"),
            generation: harness.coordinator.connectionGeneration
        )

        XCTAssertEqual(fake.submissions.count, 1, "it was on its way when it was taken back")
        XCTAssertEqual(harness.activations.last, .error)
        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "no conversation opens for a job taken back")
    }

    /// End tapped while the shortcut is still starting: the car is done with
    /// it, so neither its error nor its conversation comes after (#5548).
    func testAShortcutEndedAsItStartsShowsNothingAfterwards() async {
        let harness = makeHarness()
        let fake = FakeVoiceJobBackend()
        let supervisor = VoiceBackgroundJobSupervisor(backend: fake.backend, pollInterval: .seconds(3_600))
        harness.appState.voiceBackgroundJobSupervisor = supervisor
        fake.duringSubmit = { [weak supervisor, coordinator = harness.coordinator] in
            coordinator.endTapped()
            guard let supervisor, let id = supervisor.jobs.first?.id else { return }
            _ = await supervisor.cancel(jobID: id)
        }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        await harness.coordinator.performRunShortcut(
            CarPlayShortcut(title: "Brief", prompt: "give me my morning brief"),
            generation: harness.coordinator.connectionGeneration
        )

        XCTAssertEqual(fake.submissions.count, 1)
        XCTAssertNotEqual(harness.activations.last, .error)
        // End took the voice screen away, so a late error would wait here.
        XCTAssertNotEqual(harness.coordinator.pendingPresentationState, .error)
        XCTAssertFalse(harness.controller.hasLiveVoiceSession)
    }

    // MARK: CarPlay look

    func testTheVoiceScreenHasNoTopBarAndTheHomeIsUnderIt() async throws {
        guard #available(iOS 26.4, *) else { throw XCTSkip("top-bar buttons need iOS 26.4") }
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        let template = try XCTUnwrap(harness.coordinator.template)
        XCTAssertTrue(template.leadingNavigationBarButtons.isEmpty, "Browse and the tabs replace the top bar")
        XCTAssertTrue(template.trailingNavigationBarButtons.isEmpty)
        XCTAssertTrue(harness.spy.rootTemplates.last === template, "the voice screen is the root, with no ✕")
        let home = try XCTUnwrap(harness.coordinator.home?.tabBar)
        XCTAssertEqual(home.templates.map(\.tabTitle), ["Talk", "Chats", "Jobs", "Voice"])
    }

    func testReadyNamesTheListedChatOpenOnThePhone() async throws {
        let harness = makeHarness()
        harness.appState.sessions = [chatSession("trip", activity: 1)]
        harness.appState.activeSessionId = "trip"
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        await settleChats { harness.coordinator.controls.chatTitle == "trip" && harness.coordinator.isTemplatePresented }
        XCTAssertEqual(harness.coordinator.controls.chatTitle, "trip")
        let template = try XCTUnwrap(harness.coordinator.template)
        let ready = template.voiceControlStates.first { $0.identifier == CarPlayVoiceState.ready.identifier }
        XCTAssertEqual(ready?.titleVariants?.first, "Ready · trip")

        // A chat the list doesn't know names nothing.
        harness.appState.activeSessionId = "unlisted"
        XCTAssertNil(CarPlayVoiceCoordinator.listenChatTitle(in: harness.appState, mode: .classic, chosenChat: nil))
        XCTAssertNil(CarPlayVoiceCoordinator.listenChatTitle(in: harness.appState, mode: .gptLive, chosenChat: nil),
                     "a live call's Listen starts a new chat")
        let picked = CarPlayChatRow(sessionID: "p", storedSessionID: nil, title: "Picked", detail: "")
        XCTAssertEqual(CarPlayVoiceCoordinator.listenChatTitle(in: harness.appState, mode: .gptLive, chosenChat: picked), "Picked")
    }

    func testTheReadyTitleFollowsThePhoneWhileTheCarRestsAtReady() async throws {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        XCTAssertNil(harness.coordinator.controls.chatTitle)

        var renamed = chatSession("trip", activity: 1)
        harness.appState.sessions = [renamed]
        harness.appState.activeSessionId = "stored-trip"
        await settleChats { harness.coordinator.controls.chatTitle == "trip" }
        XCTAssertEqual(harness.coordinator.controls.chatTitle, "trip", "matched by its stored id too")

        renamed.title = "Road trip"
        harness.appState.sessions = [renamed]
        await settleChats { harness.coordinator.controls.chatTitle == "Road trip" }
        XCTAssertEqual(harness.coordinator.controls.chatTitle, "Road trip")
    }

    func testTheAgentsPictureFollowsTheProfileFromConnectAndAtReady() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("first.png")
        let second = folder.appendingPathComponent("second.png")
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }.pngData())
        try png.write(to: first)
        try png.write(to: second)

        let harness = makeHarness()
        let profile = harness.appState.activeProfile
        harness.appState.profileAvatarURLs[profile] = first
        harness.coordinator.handleConnect(harness.spy)
        XCTAssertEqual(harness.coordinator.controls.picture?.url, first, "the picture from connect, before Ready")
        await harness.coordinator.waitForPresentation()

        harness.appState.profileAvatarURLs[profile] = second
        await settleChats { harness.coordinator.controls.picture?.url == second }
        XCTAssertEqual(harness.coordinator.controls.picture?.url, second, "a new picture at Ready takes a new template")

        harness.appState.profileAvatarURLs.removeValue(forKey: profile)
        await settleChats { harness.coordinator.controls.picture == nil }
        XCTAssertNil(harness.coordinator.controls.picture, "no picture, the orb")
    }

    /// A far agent wears its own dashboard's picture, and one picked on
    /// the tabs brings it back to the voice screen with the conversation.
    func testAFarAgentsPictureComesBackFromTheTabs() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }.pngData())
        let own = folder.appendingPathComponent("own.png")
        let far = folder.appendingPathComponent("far.png")
        try png.write(to: own)
        try png.write(to: far)

        let harness = makeHarness()
        let screen = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.invalid", combined: true)
        let farDashboard = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://vps.invalid", combined: true)
        harness.appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: screen.id, dashboards: [screen, farDashboard])
        harness.appState.combinedDashboardBots[farDashboard.id] = CombinedDashboardBots(
            client: ObjectIdentifier(harness.appState), bots: [], avatars: ["atlas": far], at: Date()
        )
        harness.appState.profileAvatarURLs[harness.appState.activeProfile] = own
        let atlas = CarPlayAgent(dashboardID: farDashboard.id, profile: "atlas")
        XCTAssertEqual(CarPlayVoiceCoordinator.agentPicture(in: harness.appState, farAgent: atlas)?.url, far)
        XCTAssertEqual(CarPlayVoiceCoordinator.agentPicture(in: harness.appState, farAgent: nil)?.url, own)

        harness.coordinator.chatCatalogLoader = { _ in }
        harness.coordinator.farChatsLoader = { _, _ in }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        XCTAssertEqual(harness.coordinator.controls.picture?.url, own)
        harness.coordinator.showHome()
        for _ in 0..<50 where !harness.coordinator.isBrowsing { await Task.yield() }
        XCTAssertTrue(harness.coordinator.isBrowsing)

        harness.coordinator.pickFarAgentForTesting(atlas)
        harness.coordinator.conversationStartingOnPhone(in: harness.appState)
        XCTAssertFalse(harness.coordinator.isBrowsing)
        XCTAssertEqual(harness.coordinator.controls.picture?.url, far, "the picked agent's picture, before Ready")

        // A new picture on the far dashboard reaches the car at Ready. The
        // refresh Ready schedules runs first and keeps the old one, so the
        // new picture below comes from the far dashboard's own change
        // (issue 3514).
        await harness.coordinator.waitForPresentation()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(harness.coordinator.controls.picture?.url, far, "nothing changed on the far dashboard yet")
        let farNew = folder.appendingPathComponent("far-new.png")
        try png.write(to: farNew)
        harness.appState.combinedDashboardBots[farDashboard.id] = CombinedDashboardBots(
            client: ObjectIdentifier(harness.appState), bots: [], avatars: ["atlas": farNew], at: Date()
        )
        await settleChats { harness.coordinator.controls.picture?.url == farNew }
        XCTAssertEqual(harness.coordinator.controls.picture?.url, farNew, "the far dashboard's new picture")
        harness.coordinator.handleDisconnect()
    }

    func testTheReadyTitleWaitsWhileAListIsUp() async throws {
        let harness = makeHarness()
        harness.coordinator.chatCatalogLoader = { _ in }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.showChats()
        let installs = harness.spy.voiceRootCount

        harness.appState.sessions = [chatSession("trip", activity: 1)]
        harness.appState.activeSessionId = "trip"
        // Thinking, not listening: listening brings the voice screen back.
        harness.coordinator.handleControllerState(.thinking)
        harness.coordinator.handleControllerState(.idle)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(harness.spy.voiceRootCount, installs, "a new template would pop the list")
        XCTAssertNil(harness.coordinator.controls.chatTitle)

        // A conversation brings the voice screen back; at Ready it names
        // the chat.
        harness.coordinator.handleControllerState(.listening)
        await harness.coordinator.waitForPresentation()
        XCTAssertFalse(harness.coordinator.isBrowsing)
        harness.coordinator.handleControllerState(.idle)
        await settleChats { harness.coordinator.controls.chatTitle == "trip" }
        XCTAssertEqual(harness.coordinator.controls.chatTitle, "trip", "back on the voice screen, Ready names it")
    }

    /// New controls while the home shows would present a new voice
    /// screen over it; the voice screen gets them once it comes back,
    /// built for them, exactly once.
    func testNewControlsWhileAListIsUpWaitForTheVoiceScreen() async throws {
        let harness = makeHarness()
        harness.coordinator.chatCatalogLoader = { _ in }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        let lists: [@MainActor () -> Void] = [{ harness.coordinator.showHome(tab: .jobs) }, { harness.coordinator.showChats() }]
        for browse in lists {
            browse()
            XCTAssertTrue(harness.coordinator.isBrowsing)
            let installs = harness.spy.voiceRootCount
            let dismisses = harness.spy.homeRootCount
            var changed = harness.coordinator.controls
            changed.isMicrophoneMuted.toggle()

            harness.coordinator.updateControls(changed)
            for _ in 0..<20 { await Task.yield() }

            XCTAssertEqual(harness.spy.voiceRootCount, installs, "the home stays up")
            XCTAssertEqual(harness.spy.homeRootCount, dismisses)

            let earlier = try XCTUnwrap(harness.coordinator.template)
            harness.coordinator.handleControllerState(.listening)
            await harness.coordinator.waitForPresentation()
            for _ in 0..<20 { await Task.yield() }

            XCTAssertEqual(harness.spy.voiceRootCount, installs + 1, "back on the voice screen, the new controls install once")
            XCTAssertFalse(harness.coordinator.template === earlier)
            XCTAssertEqual(harness.coordinator.templateControls, changed)
            XCTAssertEqual(harness.spy.homeRootCount, dismisses, "nothing to take down first")
            harness.coordinator.handleControllerState(.idle)
        }
    }

    // MARK: Chat list follows the chats (#514)

    private func chatSession(_ id: String, activity: TimeInterval) -> SessionSummary {
        SessionSummary(
            id: id,
            storedSessionId: "stored-\(id)",
            alternateIds: [],
            title: id,
            model: "Hermes",
            updatedLabel: "now",
            lastActivityAt: activity,
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
    }

    /// Steps the main actor until `done`, capped at 10 s of wall clock.
    private func settleChats(until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !done(), Date() < deadline { await Task.yield() }
    }

    private func listTexts(_ list: CPListTemplate) -> [String] {
        list.sections.flatMap(\.items).compactMap { ($0 as? CPListItem)?.text }
    }

    func testAChatListOpenedBeforeTheChatsLoadedFillsInWhenTheyArrive() async throws {
        let harness = makeHarness()
        var loads = 0
        harness.coordinator.chatCatalogLoader = { [self] appState in
            loads += 1
            appState.sessions = [chatSession("older", activity: 1), chatSession("newer", activity: 2)]
        }
        harness.coordinator.handleConnect(harness.spy)

        harness.coordinator.showChats()
        let list = try XCTUnwrap(harness.coordinator.home?.chats)
        XCTAssertEqual(listTexts(list), ["New voice chat", "Loading chats…"], "the list says the chats are coming")

        await settleChats { listTexts(list).count == 3 }
        XCTAssertEqual(loads, 1, "a list with no chats asks for them")
        XCTAssertEqual(listTexts(list), ["New voice chat", "newer", "older"])
        XCTAssertEqual(list.sections.map(\.header), [nil, "Recent"])
        XCTAssertTrue(harness.coordinator.isObservingChats)
    }

    func testAChatListOpenedWhileConnectingLoadsTheChatsOnceConnected() async throws {
        let harness = makeHarness(connected: false)
        harness.appState.connection = HermesConnection(baseUrl: "https://example.com", ticket: "test-ticket")
        harness.appState.showLogin = false
        var loads = 0
        harness.coordinator.chatCatalogLoader = { [self] appState in
            loads += 1
            appState.sessions = [chatSession("chat", activity: 1)]
        }
        harness.coordinator.handleConnect(harness.spy)

        harness.coordinator.showChats()
        let list = try XCTUnwrap(harness.coordinator.home?.chats)
        XCTAssertEqual(listTexts(list), ["New voice chat", "Connecting…"])
        XCTAssertEqual(loads, 0, "nothing to load from yet")

        harness.appState.isConnected = true
        await settleChats { listTexts(list).count == 2 && listTexts(list).last == "chat" }
        XCTAssertEqual(loads, 1)
        XCTAssertEqual(listTexts(list), ["New voice chat", "chat"])
    }

    func testAChatListWithChatsLoadsNothingAndFollowsPinning() async throws {
        let harness = makeHarness()
        var loads = 0
        harness.coordinator.chatCatalogLoader = { _ in loads += 1 }
        let pinned = chatSession("pin-me", activity: 1)
        harness.appState.sessions = [pinned, chatSession("other", activity: 2)]
        harness.coordinator.handleConnect(harness.spy)

        harness.coordinator.showChats()
        let list = try XCTUnwrap(harness.coordinator.home?.chats)
        XCTAssertEqual(list.sections.map(\.header), [nil, "Recent"])

        harness.appState.toggleSessionPinned(pinned)
        await settleChats { list.sections.count == 3 }
        XCTAssertEqual(list.sections.map(\.header), [nil, "Pinned", "Recent"])
        XCTAssertEqual(loads, 0, "chats already here are not loaded again")
    }

    /// #3322's and #3323's reviews (issue 3324): a far agent's chat read
    /// that brings nothing back counts its failures for that agent alone,
    /// and starts over on another agent (the Chats tab read afresh, back
    /// to an earlier one included) and on a read that lands.
    func testAFarAgentsChatBackoffStartsOverOnAnotherAgentOrALandedRead() async throws {
        let harness = makeHarness()
        let screen = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.invalid", combined: true)
        let farDashboard = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://vps.invalid", combined: true)
        harness.appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: screen.id, dashboards: [screen, farDashboard])
        XCTAssertTrue(harness.appState.isInCombinedGroup(farDashboard.id))
        var farReads = 0
        harness.coordinator.chatCatalogLoader = { _ in }
        harness.coordinator.farChatsLoader = { _, _ in farReads += 1 }
        harness.coordinator.farChatsRetryWait = { _ in .milliseconds(300) }
        harness.coordinator.handleConnect(harness.spy)
        harness.coordinator.pickFarAgentForTesting(CarPlayAgent(dashboardID: farDashboard.id, profile: "atlas"))
        func failures() -> (key: String, count: Int)? {
            harness.coordinator.farChatsFailures.map { ($0.key, $0.count) }
        }

        harness.coordinator.showChats()
        let list = try XCTUnwrap(harness.coordinator.home?.chats)
        await settleChats { (failures()?.count ?? 0) >= 2 }
        XCTAssertGreaterThanOrEqual(failures()?.count ?? 0, 2, "the same agent's reads count up")
        XCTAssertGreaterThanOrEqual(farReads, 2)

        // Another agent of that dashboard: its own count, from one.
        harness.coordinator.pickFarAgentForTesting(CarPlayAgent(dashboardID: farDashboard.id, profile: "kazuha"))
        await settleChats { failures()?.key.hasSuffix("|kazuha") == true }
        XCTAssertEqual(failures()?.count, 1, "another agent starts over")

        // Back to the first agent: its count starts over too.
        harness.coordinator.pickFarAgentForTesting(CarPlayAgent(dashboardID: farDashboard.id, profile: "atlas"))
        await settleChats { failures()?.key.hasSuffix("|atlas") == true }
        XCTAssertEqual(failures()?.count, 1, "an agent picked again starts over")
        harness.coordinator.pickFarAgentForTesting(CarPlayAgent(dashboardID: farDashboard.id, profile: "kazuha"))
        await settleChats { failures()?.key.hasSuffix("|kazuha") == true }

        // A read that lands (the phone's own poll, say) ends it, and the
        // retry sleeping meanwhile asks nothing more.
        var landed = chatSession("far-1", activity: 1)
        landed.profile = "kazuha"
        harness.appState.combinedDashboardChats[farDashboard.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(NSObject()), profiles: ["kazuha"], sessions: [landed], at: Date()
        )
        await settleChats { failures() == nil }
        XCTAssertNil(failures(), "a landed read ends the backoff")
        let readsAfterLanding = farReads
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(farReads, readsAfterLanding, "nothing more is asked once a read landed")
        XCTAssertNil(failures())

        // Its read going unread again later (the dashboard's roster read
        // failed, so the profile isn't listed) asks again (#3346's reviews).
        harness.appState.combinedDashboardChats[farDashboard.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(NSObject()), profiles: [], sessions: [], at: Date()
        )
        await settleChats { farReads > readsAfterLanding }
        XCTAssertGreaterThan(farReads, readsAfterLanding, "a list unread again is asked for again")
        withExtendedLifetime(list) {}
    }

    /// #4839's review: a far agent whose dashboard isn't kept now shows
    /// the list last kept and reads it again once for the open (the read
    /// signing the dashboard in quietly), rather than leave it stale.
    func testAFarAgentOnADashboardNotKeptNowReadsItsKeptListAgainOnce() async throws {
        let harness = makeHarness()
        let screen = SavedDashboard(id: UUID(), label: "Mac", normalizedURL: "https://mac.invalid", combined: true)
        let farDashboard = SavedDashboard(id: UUID(), label: "VPS", normalizedURL: "https://vps.invalid", combined: true)
        harness.appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: screen.id, dashboards: [screen, farDashboard])
        var old = chatSession("far-old", activity: 1)
        old.profile = "atlas"
        harness.appState.combinedDashboardChats[farDashboard.id] = CombinedDashboardChats(
            bridge: ObjectIdentifier(NSObject()), profiles: ["atlas"], sessions: [old], at: Date(timeIntervalSinceNow: -600)
        )
        XCTAssertFalse(harness.appState.farDashboardKeptForCalls(farDashboard.id))
        var farReads = 0
        harness.coordinator.chatCatalogLoader = { _ in }
        harness.coordinator.farChatsLoader = { _, _ in farReads += 1 }
        harness.coordinator.handleConnect(harness.spy)
        harness.coordinator.pickFarAgentForTesting(CarPlayAgent(dashboardID: farDashboard.id, profile: "atlas"))

        harness.coordinator.showChats()
        let list = try XCTUnwrap(harness.coordinator.home?.chats)
        await settleChats { farReads >= 1 }
        XCTAssertEqual(farReads, 1, "the kept list is read again for the open")
        XCTAssertTrue(listTexts(list).contains("far-old"), "the list last kept shows meanwhile")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(farReads, 1, "once per open")
    }

    func testTheChatsTabIsKeptCurrentUntilTheCarLeaves() async throws {
        let harness = makeHarness()
        harness.coordinator.chatCatalogLoader = { _ in }
        harness.coordinator.handleConnect(harness.spy)
        let list = try XCTUnwrap(harness.coordinator.home?.chats)
        XCTAssertTrue(harness.coordinator.isObservingChats, "before the tab is opened")

        harness.appState.sessions = [chatSession("early", activity: 1)]
        await settleChats { listTexts(list).contains("early") }
        XCTAssertTrue(listTexts(list).contains("early"))

        harness.coordinator.handleDisconnect()
        XCTAssertFalse(harness.coordinator.isObservingChats, "the car leaving ends the observation")

        harness.appState.sessions = [chatSession("late", activity: 1)]
        await Task.yield()
        XCTAssertFalse(listTexts(list).contains("late"))
    }

    func testABrowseTapAfterADisconnectDoesNothing() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        harness.coordinator.handleDisconnect()

        harness.coordinator.showChats()
        harness.coordinator.showHome(tab: .jobs)
        harness.coordinator.selectVoiceMode(.gptLive)
        harness.coordinator.selectAgent(at: 0)

        XCTAssertFalse(harness.coordinator.isBrowsing)
        XCTAssertEqual(harness.spy.homeRootCount, 0)
        XCTAssertFalse(harness.coordinator.isObservingJobs)
        XCTAssertFalse(harness.appState.isGPTLiveEnabled, "a stale list never changes the saved mode")
    }

    /// Issue 1935: a live mode turned on during a classic conversation in
    /// the car (Settings > Voice, an agent's config write) ends it, so the
    /// call never goes on listening behind the new mode's idle screen.
    func testTurningOnALiveModeDuringAClassicCallEndsTheCall() async {
        for enable in [
            { (appState: AppState) in appState.setGeminiLiveEnabled(true) },
            { (appState: AppState) in appState.setQwenLiveEnabled(true) },
            { (appState: AppState) in appState.setGPTLiveEnabled(true) },
            { (appState: AppState) in appState.setGrokLiveEnabled(true) },
        ] {
            let harness = makeHarness()
            harness.coordinator.handleConnect(harness.spy)
            harness.openVoice(session: "session-1")
            await harness.controller.startListening()
            XCTAssertTrue(harness.controller.hasLiveVoiceSession)
            XCTAssertEqual(harness.coordinator.observedVoiceMode, .classic)

            enable(harness.appState)
            // The setters tell `CarPlayVoiceCoordinator.shared`; the
            // harness's own coordinator gets the same notice here.
            harness.coordinator.voiceModeChanged(in: harness.appState)

            XCTAssertFalse(harness.controller.hasLiveVoiceSession, "the classic call ends with the switch")
            XCTAssertFalse(harness.appState.showVoiceSheet)
            XCTAssertNotEqual(harness.coordinator.observedVoiceMode, .classic, "the car shows the new mode")
            harness.coordinator.handleDisconnect()
        }
    }

    func testPickingAVoiceModeFromTheCarSwitchesTheProfileMode() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        XCTAssertEqual(harness.coordinator.observedVoiceMode, .classic)
        harness.coordinator.showHome(tab: .voice)

        harness.coordinator.selectVoiceMode(.gptLive)

        XCTAssertTrue(harness.appState.isGPTLiveEnabled)
        XCTAssertEqual(harness.coordinator.observedVoiceMode, .gptLive, "the car follows the new mode")
        XCTAssertTrue(harness.coordinator.isBrowsing, "the Voice tab stays up, its mark moved")
        XCTAssertEqual(harness.coordinator.selectedTab, .voice)

        harness.coordinator.selectVoiceMode(.classic)
        XCTAssertFalse(harness.appState.isGPTLiveEnabled)
        XCTAssertEqual(harness.coordinator.observedVoiceMode, .classic)
    }

    func testLocalLiveIsACarPlayModeAndItsHandsFreeOptionIsListedAsClassic() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)

        harness.coordinator.selectVoiceMode(.localLive)
        XCTAssertTrue(harness.appState.isLocalLiveEnabled)
        XCTAssertTrue(harness.appState.isLocalLiveAgent, "picked in the car, as Settings' Local saves it")
        XCTAssertEqual(harness.coordinator.observedVoiceMode, .localLive)
        XCTAssertEqual(CarPlayBrowse.modeRows(current: .localLive).filter(\.isSelected).map(\.title), ["Local Live"])

        // Classic's hands-free option on the speech server runs on Local
        // Live's controller in the car too, and is listed as Classic, as on
        // the phone.
        harness.appState.setLocalLiveAgent(false)
        XCTAssertEqual(CarPlayVoiceMode.current(in: harness.appState), .localLive)
        XCTAssertEqual(CarPlayVoiceMode.listed(in: harness.appState), .classic)
        XCTAssertEqual(harness.coordinator.observedVoiceMode, .localLive)

        // Classic is already what the list shows: picking it changes nothing.
        harness.coordinator.selectVoiceMode(.classic)
        XCTAssertTrue(harness.appState.isLocalLiveEnabled)

        // Local picked from there moves to agent mode.
        harness.coordinator.selectVoiceMode(.localLive)
        XCTAssertTrue(harness.appState.isLocalLiveAgent)
        XCTAssertEqual(CarPlayVoiceMode.listed(in: harness.appState), .localLive)

        harness.coordinator.selectVoiceMode(.classic)
        XCTAssertFalse(harness.appState.isLocalLiveEnabled)
        XCTAssertEqual(harness.coordinator.observedVoiceMode, .classic)
    }

    func testEachCarPlayModeSavesTheSettingsModeOfTheSameName() {
        XCTAssertEqual(CarPlayVoiceMode.all.map(\.choice), [.classic, .gemini, .qwen, .gpt, .grok, .local])
    }

    func testSentTurnPlaysTheStatusSoundUnlessTurnedOff() async throws {
        let harness = makeHarness()
        let defaults = makeScratchDefaults("CarPlaySounds")
        let preferences = CarPlayPreferences(defaults: defaults)
        var played: [CarPlayEarcon] = []
        harness.coordinator.preferencesProvider = { preferences }
        harness.coordinator.earconPlayer = { played.append($0) }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        harness.coordinator.handleControllerState(.listening)
        harness.coordinator.handleControllerState(.thinking)
        XCTAssertEqual(played, [.sent])

        preferences.setPlaysSounds(false)
        harness.coordinator.handleControllerState(.listening)
        harness.coordinator.handleControllerState(.thinking)
        XCTAssertEqual(played, [.sent], "the setting turns the sounds off")
    }

    func testContinuousConversationOffCanReListenThroughCarPlayWithoutChangingThePreference() async {
        let harness = makeHarness(continuousConversation: false)
        harness.appState.activeSessionId = "existing-session"
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()
        XCTAssertEqual(harness.controller.state, .listening)
        let preferenceBefore = harness.appState.continuousConversationEnabled
        // Simulate the continuous-OFF end-of-turn settle (the controller's
        // own turn-end logic is covered by its suite): the shared session is
        // logically open and settled, so CarPlay returns to Ready.
        harness.controller.suspendRuntimeForLifecycle()
        XCTAssertEqual(harness.activations.last, .ready, "Ready offers the Listen control again")

        await harness.coordinator.performStartListeningTurn(generation: harness.coordinator.connectionGeneration)

        XCTAssertEqual(harness.controller.state, .listening, "the driver can start another listening turn")
        XCTAssertFalse(harness.controller.isRuntimeSuspended, "the re-listen re-arms the settled runtime")
        XCTAssertEqual(
            harness.appState.continuousConversationEnabled, preferenceBefore,
            "re-listening never overrides the saved Continuous Conversation preference"
        )
    }

    // MARK: unavailability

    func testVoiceUnavailableSettlesIntoErrorStateWithoutMicrophone() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness(connected: false)
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.coordinator.handleConnect(harness.spy)
        let generation = harness.coordinator.connectionGeneration

        await harness.coordinator.establishVoice(generation: generation)
        await harness.coordinator.waitForPresentation()

        XCTAssertEqual(harness.activations.last, .error, "unavailable Hermes settles into the error state")
        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "no Voice conversation was acquired")
        XCTAssertEqual(harness.capture.startCount, 0, "the microphone is never acquired")
        XCTAssertTrue(harness.coordinator.isConnected, "the CarPlay scene stays stable")
    }

    // MARK: connection still being restored (phone locked in the car)

    func testDeferredPrepareWaitsForTheConnectionAndThenListens() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "existing-session"
        // A saved-connection restore is still in flight when CarPlay connects.
        harness.appState.isConnected = false
        harness.appState.isConnecting = true
        var waits = 0
        harness.coordinator.connectionWaiter = { appState in
            waits += 1
            appState.isConnecting = false
            appState.isConnected = true
            return true
        }
        harness.coordinator.handleConnect(harness.spy)

        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()

        XCTAssertEqual(waits, 1, "the deferred prepare waited for the connection once")
        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "the retried prepare armed the conversation")
        XCTAssertEqual(harness.controller.state, .listening)
        XCTAssertNotEqual(harness.activations.last, .error, "a connection seconds away is not Voice unavailable")
    }

    func testDeferredListenTapWaitsForTheConnectionAndThenListens() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "existing-session"
        harness.appState.isConnected = false
        harness.appState.isConnecting = true
        harness.coordinator.connectionWaiter = { appState in
            appState.isConnecting = false
            appState.isConnected = true
            return true
        }
        harness.coordinator.handleConnect(harness.spy)

        await harness.coordinator.performStartListeningTurn(generation: harness.coordinator.connectionGeneration)

        XCTAssertTrue(harness.controller.hasLiveVoiceSession)
        XCTAssertEqual(harness.controller.state, .listening)
    }

    func testConnectionThatNeverArrivesStillSettlesIntoErrorState() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.isConnected = false
        harness.appState.isConnecting = true
        harness.coordinator.connectionWaiter = { _ in false }
        harness.coordinator.handleConnect(harness.spy)

        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()

        XCTAssertEqual(harness.activations.last, .error)
        XCTAssertFalse(harness.controller.hasLiveVoiceSession)
        XCTAssertEqual(harness.capture.startCount, 0, "the microphone is never acquired")
    }

    func testConnectionArrivingAfterDisconnectDoesNotReopenVoice() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.isConnected = false
        harness.appState.isConnecting = true
        let coordinator = harness.coordinator
        coordinator.connectionWaiter = { [weak coordinator] appState in
            // The car disconnects while the connection is still restoring.
            coordinator?.handleDisconnect()
            appState.isConnecting = false
            appState.isConnected = true
            return true
        }
        coordinator.handleConnect(harness.spy)

        await coordinator.establishVoice(generation: coordinator.connectionGeneration)

        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "a stale wait cannot reopen Voice")
        XCTAssertEqual(harness.capture.startCount, 0)
    }

    func testDisconnectCancelsAnInFlightConnectionWait() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.isConnected = false
        harness.appState.isConnecting = true
        let coordinator = harness.coordinator
        // The real waiter with a long timeout: only cancellation ends it.
        coordinator.connectionWaiter = nil
        coordinator.connectionWaitTimeout = .seconds(60)
        coordinator.handleConnect(harness.spy)
        let generation = coordinator.connectionGeneration

        let establish = Task { @MainActor in
            await coordinator.establishVoice(generation: generation)
        }
        for _ in 0..<20 { await Task.yield() }
        coordinator.handleDisconnect()
        let start = ContinuousClock.now
        await establish.value

        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10), "the stale wait resolved at once")
        XCTAssertFalse(harness.controller.hasLiveVoiceSession)
    }

    /// End tapped while a start waits for the connection: the cancelled
    /// wait is not a connection that never arrived, so the car stays on the
    /// Ready End brought it to instead of showing Error.
    func testEndTappedDuringTheConnectionWaitNeverShowsError() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "existing-session"
        harness.appState.isConnected = false
        harness.appState.isConnecting = true
        harness.coordinator.connectionWaiter = { _ in
            harness.coordinator.endTapped()
            return false
        }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()

        XCTAssertFalse(harness.activations.contains(.error), "End is not a failed connection: \(harness.activations)")
        XCTAssertEqual(harness.activations.last, .ready, "the car is left on the Ready End showed")
        XCTAssertFalse(harness.controller.hasLiveVoiceSession)
        XCTAssertEqual(harness.capture.startCount, 0, "the microphone is never acquired")
    }

    /// A second start while the first still waits takes the wait over; the
    /// first's cancelled wait shows no Error over the second's listening.
    func testAStartSupersedingAWaitingStartShowsNoErrorFromTheFirst() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "existing-session"
        harness.appState.isConnected = false
        harness.appState.isConnecting = true
        var waits = 0
        harness.coordinator.connectionWaiter = { appState in
            waits += 1
            if waits == 1 {
                // The first start's wait ends only when the second cancels it.
                try? await Task.sleep(for: .seconds(30))
                return false
            }
            appState.isConnecting = false
            appState.isConnected = true
            return true
        }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        let generation = harness.coordinator.connectionGeneration

        let first = Task { @MainActor in
            await harness.coordinator.establishVoice(generation: generation)
        }
        for _ in 0..<500 where waits < 1 { await Task.yield() }
        XCTAssertEqual(waits, 1, "the first start is waiting for the connection")
        let start = ContinuousClock.now
        await harness.coordinator.performStartListeningTurn(generation: generation)
        await first.value

        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10), "the first wait was cancelled, not timed out")
        XCTAssertEqual(waits, 2)
        XCTAssertFalse(harness.activations.contains(.error), "the superseded start showed Error: \(harness.activations)")
        XCTAssertEqual(harness.controller.state, .listening, "the second start listens")
        XCTAssertEqual(harness.activations.last, .listening)
    }

    /// The phone switches to a live mode while a classic start waits for
    /// Hermes (#999): the old start neither stops the new mode's call nor
    /// carries on into a classic listening turn.
    func testAClassicStartWaitingForHermesStopsWhenTheModeTurnsLive() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "existing-session"
        harness.appState.isConnected = false
        harness.appState.isConnecting = true
        harness.coordinator.connectionWaiter = { appState in
            appState.setGeminiLiveEnabled(true)
            appState.isConnecting = false
            appState.isConnected = true
            return true
        }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        await harness.coordinator.performStartListeningTurn(generation: harness.coordinator.connectionGeneration)

        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "classic Voice wasn't prepared for a live mode")
        XCTAssertNotEqual(harness.controller.state, .listening)
        XCTAssertEqual(harness.capture.startCount, 0, "the microphone is never acquired")
        XCTAssertFalse(harness.activations.contains(.error), "\(harness.activations)")
    }

    /// A switch to a live mode that lands while the prepare is arming
    /// classic Voice: the prepare closes the conversation it armed instead
    /// of leaving it open behind the new mode.
    func testAModeSwitchDuringAClassicPrepareClosesWhatThePrepareArmed() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "existing-session"
        let requester = HeldOnceVoiceConfigRequester()
        harness.appState.voiceCapabilityRequesterForTesting = requester
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        let generation = harness.coordinator.connectionGeneration

        let start = Task { @MainActor in
            await harness.coordinator.establishVoice(generation: generation)
        }
        for _ in 0..<500 where !requester.isHolding { await Task.yield() }
        XCTAssertTrue(requester.isHolding, "the classic prepare is in flight")
        XCTAssertFalse(harness.controller.hasLiveVoiceSession)

        harness.appState.setGeminiLiveEnabled(true)
        requester.release()
        await start.value

        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "the classic conversation the prepare armed was closed")
        XCTAssertNotEqual(harness.controller.state, .listening)
    }

    /// End, then Listen, while the first start's prepare is still on its
    /// way: End closes what that start opens, but not the conversation the
    /// driver's Listen opened meanwhile (there is one classic conversation).
    func testAStartEndedThenSupersededByListenLeavesTheListenConversationOpen() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "existing-session"
        let requester = HeldOnceVoiceConfigRequester()
        harness.appState.voiceCapabilityRequesterForTesting = requester
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        let generation = harness.coordinator.connectionGeneration

        let first = Task { @MainActor in
            await harness.coordinator.establishVoice(generation: generation)
        }
        for _ in 0..<500 where !requester.isHolding { await Task.yield() }
        XCTAssertTrue(requester.isHolding, "the first start's prepare is in flight")

        harness.coordinator.endTapped()
        harness.coordinator.startListeningTurn()
        for _ in 0..<500 where harness.controller.state != .listening { await Task.yield() }
        XCTAssertEqual(harness.controller.state, .listening, "the driver's Listen opened a conversation")

        requester.release()
        await first.value

        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "the ended start closed the driver's Listen conversation")
        XCTAssertFalse(harness.activations.contains(.error), "\(harness.activations)")
    }

    /// End, Listen, End while an older start's prepare is in flight: the
    /// driver ended both, so the older start's late conversation is closed
    /// too, not left running behind a Ready car.
    func testAStartEndedThenListenThenEndedAgainLeavesNoConversationOpen() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "existing-session"
        let requester = HeldOnceVoiceConfigRequester()
        harness.appState.voiceCapabilityRequesterForTesting = requester
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        let generation = harness.coordinator.connectionGeneration

        let first = Task { @MainActor in
            await harness.coordinator.establishVoice(generation: generation)
        }
        for _ in 0..<500 where !requester.isHolding { await Task.yield() }
        XCTAssertTrue(requester.isHolding, "the first start's prepare is in flight")

        harness.coordinator.endTapped()
        harness.coordinator.startListeningTurn()
        for _ in 0..<500 where harness.controller.state != .listening { await Task.yield() }
        XCTAssertEqual(harness.controller.state, .listening, "the driver's Listen opened a conversation")
        harness.coordinator.endTapped()

        requester.release()
        await first.value

        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "the driver ended every start; none may stay open")
        XCTAssertFalse(harness.activations.contains(.error), "\(harness.activations)")
    }

    /// The live-mode version: a connect-time GPT-Live start slow to go
    /// active, with the driver's Listen and End (in either order) before it
    /// does. The ended start's late call is closed: the driver ended every
    /// start, and the Listen before the last End protects nothing.
    func testALiveStartEndedAroundAListenLeavesNoCallOpen() async {
        for endsFirst in [true, false] {
            let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
            addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
                defaults.removePersistentDomain(forName: suite)
            }
            harness.appState.activeSessionId = "existing-session"
            harness.coordinator.handleConnect(harness.spy)
            await harness.coordinator.waitForPresentation()
            harness.appState.setGPTLiveEnabled(true)
            let session = FakeGPTLiveSessionControl()
            let client = FakeGPTLiveClient()
            _ = harness.appState.gptLiveController
            harness.appState.gptLiveController = GPTLiveConversationController(
                makeSession: { _ in session },
                availability: { try await client.availability() },
                briefing: { "[rules]" },
                supervisor: harness.appState.voiceBackgroundJobSupervisor,
                requestPermission: { true }
            )
            var held: CheckedContinuation<Void, Never>?
            var didHold = false
            harness.coordinator.liveCallStartGate = {
                guard !didHold else { return }
                didHold = true
                await withCheckedContinuation { held = $0 }
            }
            let generation = harness.coordinator.connectionGeneration

            let first = Task { @MainActor in
                await harness.coordinator.establishVoice(generation: generation)
            }
            for _ in 0..<500 where held == nil { await Task.yield() }
            XCTAssertNotNil(held, "the connect-time call is still starting")

            if endsFirst { harness.coordinator.endTapped() }
            harness.coordinator.startListeningTurn()
            for _ in 0..<500 where !harness.appState.gptLiveController.isActive { await Task.yield() }
            XCTAssertTrue(harness.appState.gptLiveController.isActive, "the driver's Listen started a call")
            harness.coordinator.endTapped()
            XCTAssertFalse(harness.appState.gptLiveController.isActive, "End closed the driver's call")

            held?.resume()
            await first.value

            XCTAssertFalse(harness.appState.gptLiveController.isActive,
                           "the driver ended every start; no call may stay open (ends first: \(endsFirst))")
            // End takes the driver home: the voice screen is put away, and
            // the next one opens on Ready (no state is activated on a
            // screen that isn't up).
            XCTAssertTrue(harness.coordinator.isBrowsing, "ends first: \(endsFirst)")
            XCTAssertEqual(harness.coordinator.pendingPresentationState ?? .ready, .ready,
                           "\(harness.activations), ends first: \(endsFirst)")
            harness.coordinator.handleDisconnect()
        }
    }

    func testWaitingForTheConnectionShowsProcessingInsteadOfReady() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "existing-session"
        harness.appState.isConnected = false
        harness.appState.isConnecting = true
        var activationsDuringWait: [CarPlayVoiceState] = []
        harness.coordinator.connectionWaiter = { appState in
            activationsDuringWait = harness.activations
            appState.isConnecting = false
            appState.isConnected = true
            return true
        }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)

        XCTAssertEqual(activationsDuringWait.last, .processing)
        XCTAssertEqual(harness.activations.last, .listening)
    }

    func testAwaitConnectionResolvesWhenTheConnectionLands() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        let appState = harness.appState
        appState.isConnected = false
        Task { @MainActor in
            await Task.yield()
            appState.isConnected = true
        }

        let connected = await CarPlayVoiceCoordinator.awaitConnection(of: appState, timeout: .seconds(5))

        XCTAssertTrue(connected)
    }

    func testAwaitConnectionTimesOut() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.isConnected = false

        let connected = await CarPlayVoiceCoordinator.awaitConnection(
            of: harness.appState,
            timeout: .milliseconds(20)
        )

        XCTAssertFalse(connected)
    }

    // MARK: stale-generation fencing

    func testStaleDisconnectCannotResurrectVoice() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.coordinator.handleConnect(harness.spy)
        let staleGeneration = harness.coordinator.connectionGeneration

        harness.coordinator.handleDisconnect()
        XCTAssertFalse(harness.controller.hasLiveVoiceSession)
        XCTAssertEqual(harness.spy.voiceRootCount, 1, "the dead interface controller is not touched again")

        // The connect-time establishment completes AFTER the disconnect: the
        // rotated generation must make it a silent no-op.
        await harness.coordinator.establishVoice(generation: staleGeneration)

        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "a stale completion cannot reopen Voice")
        XCTAssertNil(harness.appState.suspendedVoiceConversation)
        XCTAssertFalse(harness.coordinator.isConnected)
    }

    func testStaleReconnectCannotMutateTheNewConnection() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        // connect A → disconnect → reconnect B
        harness.coordinator.handleConnect(harness.spy)
        let staleGeneration = harness.coordinator.connectionGeneration
        harness.coordinator.handleDisconnect()
        harness.coordinator.handleConnect(harness.spy)
        XCTAssertGreaterThan(harness.coordinator.connectionGeneration, staleGeneration)

        // Stale async work from connection A completes under B's session.
        await harness.coordinator.performStartListeningTurn(generation: staleGeneration)

        XCTAssertEqual(harness.controller.state, .idle, "stale A work must not drive B's Voice")
        XCTAssertFalse(harness.controller.hasLiveVoiceSession)
        XCTAssertEqual(harness.spy.voiceRootCount, 2, "B's template is installed exactly once")
    }

    // MARK: surface reporting

    func testDisconnectCancelsStateObservation() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.coordinator.handleConnect(harness.spy)
        harness.coordinator.handleDisconnect()
        XCTAssertTrue(harness.activations.isEmpty, "nothing is forwarded without a bound interface")

        await harness.controller.startListening()

        XCTAssertTrue(harness.activations.isEmpty, "no CarPlay state is forwarded after disconnect")
    }
}

// MARK: - Review-driven regressions (gate re-assert, stale prepare, attach)

@MainActor
final class CarPlayVoiceLifecycleRegressionTests: XCTestCase {
    /// The reconnect flow every CarPlay driver hits: Voice live on CarPlay,
    /// the phone locks, the car disconnects (runtime released, gate false),
    /// then wireless CarPlay re-associates while the phone is still locked.
    /// The Listen button must reach the microphone — no scene-phase event
    /// fires while locked, so the surface activation itself must re-assert
    /// the controller's gate.
    func testReconnectAfterCarPlayOnlyDisconnectReArmsTheListenPath() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "session-1"
        harness.controller.beginVoiceTurn(sessionID: "session-1")
        await harness.controller.startListening()

        harness.coordinator.handleConnect(harness.spy)
        harness.appState.handleScenePhase(.background)
        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "CarPlay keeps Voice live across the phone lock")

        harness.coordinator.handleDisconnect()
        // No sheet presentation survives (the conversation lived on CarPlay),
        // so the release is a full stop; the reconnect re-prepares cleanly.
        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "CarPlay-only disconnect releases the runtime")
        XCTAssertFalse(harness.appState.hasActiveVoiceSurface)

        // Wireless CarPlay re-associates; the phone is still locked.
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.performStartListeningTurn(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()

        XCTAssertEqual(harness.controller.state, .listening, "the re-asserted gate lets Listen reach the microphone")
        XCTAssertFalse(harness.controller.isRuntimeSuspended, "the re-listen re-arms the suspended runtime")
        XCTAssertEqual(harness.activations.last, .listening)
    }

    func testStalePrepareCompletionWithPhoneSheetPresentingKeepsTheConversation() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()

        // A prepare captured under a DIFFERENT generation completes while the
        // phone sheet still presents Voice: the conversation is not torn
        // down — the phone legitimately presents it.
        await harness.coordinator.completeVoiceEstablishment(
            generation: harness.coordinator.connectionGeneration &+ 1,
            outcome: .handled
        )

        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "the presenting sheet keeps the conversation")
        XCTAssertEqual(harness.controller.state, .listening)
        XCTAssertNil(harness.appState.suspendedVoiceConversation)
        XCTAssertEqual(harness.capture.startCount, 1, "and capture keeps running")
    }

    func testStalePrepareCompletionWithNoPresentingSurfaceReleasesTheConversation() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        // The Voice sheet is closed and no CarPlay surface exists: a stale
        // armed session presents nothing, so the fence releases it.
        harness.appState.activeSessionId = "session-1"
        harness.controller.beginVoiceTurn(sessionID: "session-1")
        await harness.controller.startListening()

        await harness.coordinator.completeVoiceEstablishment(
            generation: harness.coordinator.connectionGeneration &+ 1,
            outcome: .handled
        )

        XCTAssertFalse(
            harness.controller.hasLiveVoiceSession,
            "the stale armed session must not survive with no presenting surface"
        )
        XCTAssertEqual(harness.controller.state, .idle)
        XCTAssertGreaterThanOrEqual(harness.capture.stopCount, 1, "capture is released")
        XCTAssertNil(harness.appState.suspendedVoiceConversation)
    }

    func testFailedAttachSettlesIntoErrorStateAndKeepsThePhoneRestorePath() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        // The phone backgrounds without CarPlay: the runtime suspends and the
        // restoration descriptor is recorded.
        harness.appState.handleScenePhase(.background)
        XCTAssertNotNil(harness.appState.suspendedVoiceConversation)
        // Capabilities collapse while backgrounded: the attach re-arm must
        // fail, and when it does the descriptor must survive.
        harness.appState.installVoiceCapabilityStateForTesting(
            bridge: DashboardTicketBridge(baseURL: "https://example.com"),
            snapshot: VoiceCapabilitySnapshot(
                isGatewayConnected: true,
                supportsTranscription: false,
                supportsSpeech: false,
                unavailableReason: "no providers"
            ),
            isVoiceEnabled: false
        )
        harness.controller.setGateway(nil)

        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)
        await harness.coordinator.waitForPresentation()

        XCTAssertEqual(harness.activations.last, .error, "a failed attach settles into the error state")
        XCTAssertNotNil(
            harness.appState.suspendedVoiceConversation,
            "a failed attach must not discard the phone-restoration descriptor"
        )
        XCTAssertEqual(harness.capture.startCount, 1, "the microphone is never acquired by the failed attach")
    }
}

// MARK: - Presentation-gated state activation

@MainActor
final class CarPlayVoicePresentationGatingTests: XCTestCase {
    private func makeSpeakingHarness() async -> CarPlayVoiceCoordinatorTests.Harness {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        let start = Date()
        harness.controller.ingestAudioLevel(0.1, at: start)
        harness.controller.ingestAudioLevel(0, at: start.addingTimeInterval(1.3))
        await harness.submits.waitUntilSubmitted(1)
        harness.controller.receiveAssistantEvent(.started(sessionID: "session-1"))
        harness.controller.receiveAssistantEvent(.delta(sessionID: "session-1", text: "Answer."))
        let speaking = await harness.controller.waitForState(.speaking)
        XCTAssertTrue(speaking, "the assistant reply is audible")
        XCTAssertEqual(harness.controller.state, .speaking)
        return harness
    }

    /// Reproduces the frozen-Ready bug: an existing Voice conversation is
    /// mid-response when CarPlay connects. The observer fires before the
    /// root template is presented, so NOTHING may be activated yet; the
    /// retained .responding activates exactly once on presentation success.
    func testConnectWhileSpeakingActivatesOnlyAfterPresentation() async {
        let harness = await makeSpeakingHarness()
        harness.spy.completesImmediately = false

        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)

        XCTAssertFalse(harness.coordinator.isTemplatePresented)
        XCTAssertEqual(harness.activations, [], "pre-presentation activation is a documented no-op")
        XCTAssertEqual(
            harness.coordinator.pendingPresentationState, .responding,
            "the latest desired state is retained, not lost"
        )

        harness.spy.completeParkedInstall()
        await harness.coordinator.waitForPresentation()

        XCTAssertTrue(harness.coordinator.isTemplatePresented)
        XCTAssertEqual(harness.activations, [.responding], "responding activates exactly once on presentation")
        XCTAssertNil(harness.coordinator.pendingPresentationState)

        // Post-presentation dedupe: a mute oscillation maps to responding and
        // must not re-activate.
        harness.controller.setOutputMuted(true)
        XCTAssertEqual(harness.activations, [.responding])
    }

    /// A parked install completion from connection A must never mark
    /// connection B's template presented or activate through it.
    func testStaleTemplateCompletionCannotPresentTheNewConnection() async {
        let harness = await makeSpeakingHarness()
        harness.spy.completesImmediately = false

        // Connect A (install parked), disconnect, connect B (install parked).
        harness.coordinator.handleConnect(harness.spy)
        let spyA = harness.spy
        harness.coordinator.handleDisconnect()
        let spyB = InterfacingSpy()
        spyB.completesImmediately = false
        harness.coordinator.handleConnect(spyB)
        XCTAssertEqual(spyB.parkedInstallCount, 1)
        XCTAssertFalse(harness.coordinator.isTemplatePresented)

        // A's late completion fires: fenced out of B.
        spyA.completeParkedInstall()
        await harness.coordinator.waitForPresentation()

        XCTAssertFalse(
            harness.coordinator.isTemplatePresented,
            "a stale completion cannot present the new connection's template"
        )
        XCTAssertEqual(harness.activations, [], "and cannot activate through it")

        // B's own completion presents normally.
        spyB.completeParkedInstall()
        await harness.coordinator.waitForPresentation()
        XCTAssertTrue(harness.coordinator.isTemplatePresented)
        XCTAssertEqual(harness.activations.last, .responding)
    }

    /// A failed install keeps the template unpresented: the desired state
    /// stays retained (a later successful presentation will activate it) and
    /// nothing is forwarded in the meantime.
    func testPresentationFailureKeepsTemplateUnpresentedAndRetainsDesiredState() {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.spy.completesImmediately = false
        harness.coordinator.handleConnect(harness.spy)
        XCTAssertEqual(harness.coordinator.pendingPresentationState, .ready)

        harness.coordinator.handleControllerState(.listening)
        harness.spy.completeParkedInstall(success: false, error: URLError(.badURL))

        XCTAssertFalse(harness.coordinator.isTemplatePresented)
        XCTAssertEqual(harness.activations, [])
        XCTAssertEqual(
            harness.coordinator.pendingPresentationState, .listening,
            "the desired state is retained across the failed presentation"
        )
    }
}

// MARK: - Single-window claim (multi-scene for CarPlay only)

@MainActor
final class ConduitWindowClaimKeeperTests: XCTestCase {
    override func setUp() {
        super.setUp()
        ConduitWindowClaimKeeper.resetForTesting()
    }

    override func tearDown() {
        ConduitWindowClaimKeeper.resetForTesting()
        super.tearDown()
    }

    func testFirstWindowClaimsAndLaterWindowsAreRejected() {
        XCTAssertTrue(ConduitWindowClaimKeeper.claimPrimaryWindow(), "the first window becomes primary")
        XCTAssertFalse(
            ConduitWindowClaimKeeper.claimPrimaryWindow(),
            "a second foreground Conduit window dismisses itself"
        )
        XCTAssertFalse(ConduitWindowClaimKeeper.claimPrimaryWindow())
    }

    func testClosingThePrimaryWindowReleasesTheClaim() {
        XCTAssertTrue(ConduitWindowClaimKeeper.claimPrimaryWindow())
        ConduitWindowClaimKeeper.releaseClaim()
        XCTAssertTrue(
            ConduitWindowClaimKeeper.claimPrimaryWindow(),
            "the next window to appear may become primary"
        )
    }
}

// MARK: - Duplicate-window dismissal source contract

final class CarPlayDuplicateWindowDismissalTests: XCTestCase {
    /// Static source contract (UIKit/iPad runtime behavior stays on the
    /// physical checklist): the duplicate-window path must dismiss the
    /// CURRENT instance via the environment-scoped `dismissWindow()`, and
    /// must never use ID-scoped `dismissWindow(id:)`, which targets the
    /// whole WindowGroup — including the primary window.
    func testDuplicateWindowUsesEnvironmentScopedDismissal() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile
            .deletingLastPathComponent()   // ConduitTests
            .deletingLastPathComponent()   // repo root
        let rootViewSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Conduit/Views/RootView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            rootViewSource.contains("dismissWindow()"),
            "the duplicate window must dismiss only itself"
        )
        XCTAssertFalse(
            rootViewSource.contains("dismissWindow(id:"),
            "ID-scoped dismissal would close the entire WindowGroup, primary included"
        )
    }
}

// MARK: - Phone-open attach to a live (CarPlay-owned) Voice session

@MainActor
final class CarPlayVoicePhoneAttachTests: XCTestCase {
    /// CarPlay owns a live conversation with transcript content; the phone
    /// sheet is NOT presented. Tapping the composer Voice control
    /// (startsFreshConversation == false) must ATTACH: same controller, same
    /// session, transcript untouched, assistant ownership preserved, sheet
    /// presented — no beginVoiceTurn reset and no "stop the current
    /// response" rejection.
    func testPhoneOpenAttachesToCarPlayOwnedLiveSessionWithoutReset() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "session-S"
        harness.controller.beginVoiceTurn(sessionID: "session-S")
        await harness.controller.startListening()
        let start = Date()
        harness.controller.ingestAudioLevel(0.1, at: start)
        harness.controller.ingestAudioLevel(0, at: start.addingTimeInterval(1.3))
        await harness.submits.waitUntilSubmitted(1)
        harness.controller.receiveAssistantEvent(.started(sessionID: "session-S"))
        harness.controller.receiveAssistantEvent(.delta(sessionID: "session-S", text: "Answer."))
        let speaking = await harness.controller.waitForState(.speaking)
        XCTAssertTrue(speaking, "the assistant reply is audible")
        XCTAssertTrue(harness.controller.hasLiveVoiceSession)
        XCTAssertFalse(harness.controller.conversationTranscript.isEmpty)
        let transcriptBefore = harness.controller.conversationTranscript

        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.establishVoice(generation: harness.coordinator.connectionGeneration)

        let opened = await harness.appState.openVoiceConversation(
            PendingVoiceIntent(profile: nil, startsFreshConversation: false, source: .composer)
        )

        XCTAssertTrue(opened)
        XCTAssertTrue(harness.appState.showVoiceSheet, "the phone sheet presents the attached conversation")
        XCTAssertEqual(harness.appState.activeSessionId, "session-S", "same session, not a new one")
        XCTAssertEqual(
            harness.controller.conversationTranscript, transcriptBefore,
            "the shared transcript survives the phone attach"
        )
        XCTAssertNil(harness.appState.errorMessage, "no spurious rejection on attach")

        // Assistant ownership survived: deltas for the same session still
        // append to the preserved transcript.
        harness.controller.receiveAssistantEvent(.delta(sessionID: "session-S", text: " More."))
        let expectedLastText = (transcriptBefore.last?.text ?? "") + " More."
        XCTAssertEqual(
            harness.controller.conversationTranscript.last?.text,
            expectedLastText,
            "assistant stream ownership is still armed for session-S"
        )
    }

    /// #558: a classic voice a Hermes call opens arms the sheet's
    /// auto-listen, unless the call was muted in CallKit before it opened.
    func testHermesCallOpenArmsAutoListenUnlessMuted() async {
        for muted in [false, true] {
            let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
            addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
                defaults.removePersistentDomain(forName: suite)
            }
            harness.appState.activeSessionId = "session-S"
            harness.controller.beginVoiceTurn(sessionID: "session-S")
            await harness.controller.startListening()
            harness.coordinator.handleConnect(harness.spy)
            if muted { harness.appState.setVoiceMutedForNativeCall(true) }

            let opened = await harness.appState.openVoiceConversation(
                PendingVoiceIntent(profile: nil, startsFreshConversation: false, source: .hermesCall)
            )

            XCTAssertTrue(opened)
            XCTAssertTrue(harness.appState.showVoiceSheet)
            XCTAssertEqual(
                harness.appState.voiceSheetShouldAutoListen, !muted,
                muted ? "a call muted before its voice opened keeps the mic off" : "the call's voice listens on its own"
            )
        }
    }

    /// #1376: a call from Hermes on Local Live opens Local Live when its
    /// answer chose a live opening (agent mode: the fast model says why
    /// Hermes called); otherwise classic voice, which was queued the news.
    func testHermesCallOnLocalLiveOpensWhatItsAnswerChose() async {
        for agent in [true, false] {
            let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
            addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
                defaults.removePersistentDomain(forName: suite)
            }
            harness.appState.activeSessionId = "session-S"
            harness.controller.beginVoiceTurn(sessionID: "session-S")
            await harness.controller.startListening()
            harness.appState.setLocalLiveEnabled(true)
            harness.appState.setLocalLiveAgent(agent)
            XCTAssertEqual(harness.appState.usesLocalLiveAgent(profile: harness.appState.activeProfile), agent)
            if harness.appState.usesLocalLiveAgent(profile: harness.appState.activeProfile) {
                harness.appState.pendingHermesCall = HermesCallOpening(kind: .done, title: "Build", result: "Green")
            }

            let opened = await harness.appState.openVoiceConversation(
                PendingVoiceIntent(profile: nil, startsFreshConversation: false, source: .hermesCall)
            )

            XCTAssertTrue(opened)
            XCTAssertEqual(harness.appState.showLocalLiveSheet, agent)
            XCTAssertEqual(harness.appState.showVoiceSheet, !agent)
            harness.appState.closeLocalLiveConversation()
            harness.appState.closeVoiceConversation()
            harness.appState.pendingHermesCall = nil
        }
    }

    /// The same continuation while an assistant turn is IN FLIGHT: phone
    /// presentation attaches instead of rejecting with "Stop the current
    /// response" merely because the live session already owns the turn.
    func testPhoneOpenAttachesWhileAssistantTurnIsInFlight() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        // The phone sheet is closed; the live Voice conversation is owned by
        // the CarPlay surface.
        harness.appState.activeSessionId = "session-S"
        harness.controller.beginVoiceTurn(sessionID: "session-S")
        await harness.controller.startListening()
        let start = Date()
        harness.controller.ingestAudioLevel(0.1, at: start)
        harness.controller.ingestAudioLevel(0, at: start.addingTimeInterval(1.3))
        await harness.submits.waitUntilSubmitted(1)
        XCTAssertEqual(harness.controller.state, .thinking, "an assistant turn is in flight")
        let transcriptBefore = harness.controller.conversationTranscript

        harness.coordinator.handleConnect(harness.spy)

        let opened = await harness.appState.openVoiceConversation(
            PendingVoiceIntent(profile: nil, startsFreshConversation: false, source: .composer)
        )

        XCTAssertTrue(opened)
        XCTAssertTrue(harness.appState.showVoiceSheet)
        XCTAssertEqual(harness.appState.activeSessionId, "session-S")
        XCTAssertEqual(
            harness.controller.conversationTranscript, transcriptBefore,
            "the in-flight turn's transcript is untouched by the attach"
        )
        XCTAssertNil(
            harness.appState.errorMessage,
            "attaching to the live session must not emit the turn-running rejection"
        )
    }
}

// MARK: - Prepare outcome semantics + surface-gate matrix

@MainActor
final class CarPlayVoicePrepareOutcomeTests: XCTestCase {
    private func makeHarness(
        voiceEnabled: Bool = true,
        activeSessionID: String? = nil
    ) -> CarPlayVoiceCoordinatorTests.Harness {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = activeSessionID
        if !voiceEnabled {
            harness.defaults.set(false, forKey: "conduit.voice.enabled.v1.https://example.com.default")
        }
        return harness
    }

    /// Voice capability unavailable: prepare is REJECTED (.failed), the
    /// open contract stays router-friendly (returns true = consumed), the
    /// error is surfaced, and NOTHING Voice-shaped is presented or armed.
    func testCapabilityUnavailableFailsPreparationWithoutPresentingVoice() async {
        let harness = makeHarness(voiceEnabled: false)

        let outcome = await harness.appState.prepareVoiceConversation(
            profile: nil,
            startsFreshConversation: false
        )

        guard case .failed(let message) = outcome else {
            return XCTFail("capability-unavailable preparation must fail, got \(outcome)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(harness.appState.errorMessage, message)
        XCTAssertFalse(harness.controller.hasLiveVoiceSession)
        XCTAssertEqual(harness.capture.startCount, 0)

        // The phone open contract: consumed (router-friendly) but Voice is
        // never presented and auto-listen is never armed.
        let opened = await harness.appState.openVoiceConversation(
            PendingVoiceIntent(profile: nil, startsFreshConversation: false, source: .composer)
        )
        XCTAssertTrue(opened, "the request is consumed with the error surfaced")
        XCTAssertEqual(harness.appState.errorMessage, message)
        XCTAssertFalse(harness.appState.showVoiceSheet, "a rejected preparation must not present Voice")
        XCTAssertFalse(harness.appState.consumeVoiceSheetAutoListen())
        XCTAssertEqual(harness.capture.startCount, 0, "the microphone is never acquired")
    }

    /// A non-fresh request with NO session (session creation is a no-op
    /// without a client here) must fail instead of presenting a dead sheet.
    func testMissingSessionFailsPreparation() async {
        let harness = makeHarness()
        XCTAssertNil(harness.appState.activeSessionId)

        let outcome = await harness.appState.prepareVoiceConversation(
            profile: nil,
            startsFreshConversation: false
        )

        guard case .failed(let message) = outcome else {
            return XCTFail("missing-session preparation must fail, got \(outcome)")
        }
        XCTAssertEqual(message, "Hermes could not prepare a voice conversation.")
        XCTAssertEqual(harness.appState.errorMessage, message)
        XCTAssertFalse(harness.controller.hasLiveVoiceSession)
        XCTAssertEqual(harness.capture.startCount, 0)
    }

    /// Fresh-session creation failure is likewise a .failed rejection.
    func testFreshSessionCreationFailureFailsPreparation() async {
        let harness = makeHarness()
        XCTAssertNil(harness.appState.activeSessionId)

        let outcome = await harness.appState.prepareVoiceConversation(
            profile: nil,
            startsFreshConversation: true
        )

        guard case .failed(let message) = outcome else {
            return XCTFail("failed fresh creation must be a .failed rejection, got \(outcome)")
        }
        XCTAssertEqual(message, "Hermes could not create the requested voice conversation.")
        XCTAssertFalse(harness.controller.hasLiveVoiceSession)
        XCTAssertEqual(harness.capture.startCount, 0)
    }

    /// Issue 2791: a call from Hermes about an approval opens Classic in the
    /// chat whose turn is paused on that approval. The paused turn writes
    /// nothing until the user answers, so the call joins it (and leaves it
    /// running) instead of failing as "Stop the current response". Any
    /// other start still refuses a running turn (#767).
    func testACallFromHermesJoinsATurnPausedOnItsApproval() async {
        let harness = makeHarness(activeSessionID: "s1")
        harness.appState.turnState = .running
        harness.appState.messages = [
            ChatMessage(
                id: "approval-1",
                role: .approval,
                content: "Delete the scratch folder?",
                timestamp: "1",
                approval: ApprovalActivity(
                    sessionId: "s1", requestId: "req-1", command: "rm -rf scratch",
                    description: "Delete the scratch folder?", choices: nil, allowPermanent: false,
                    smartDenied: false, status: .pending, choice: nil, error: nil
                )
            ),
        ]
        XCTAssertTrue(harness.appState.openChatWaitsOnUserAnswer)

        let tapped = await harness.appState.prepareVoiceConversation(profile: nil, startsFreshConversation: false)
        XCTAssertEqual(
            tapped,
            .failed("Stop the current response before starting voice in this conversation."),
            "Started any other way, Classic still waits for the reply"
        )
        harness.appState.errorMessage = nil

        let called = await harness.appState.prepareVoiceConversation(
            profile: nil, startsFreshConversation: false, joinsTurnWaitingOnUser: true
        )
        XCTAssertEqual(called, .handled)
        XCTAssertNil(harness.appState.errorMessage)
        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "Classic is armed in the call's chat")
        XCTAssertEqual(harness.appState.activeSessionId, "s1", "The same chat, not a new one")
        XCTAssertEqual(harness.appState.turnState, .running, "The paused turn is left to the user's answer")
    }

    /// Issue 2797: the join is checked again once the capability refresh
    /// ends: a card answered during it, or another chat opened meanwhile,
    /// refuses the call as a running reply does.
    func testACallFromHermesChecksItsJoinAgainAfterTheRefresh() async {
        func pendingApproval(in session: String = "s1") -> ChatMessage {
            ChatMessage(
                id: "approval-\(session)", role: .approval, content: "Delete the scratch folder?", timestamp: "1",
                approval: ApprovalActivity(
                    sessionId: session, requestId: "req-\(session)", command: "rm -rf scratch",
                    description: "Delete the scratch folder?", choices: nil, allowPermanent: false,
                    smartDenied: false, status: .pending, choice: nil, error: nil
                )
            )
        }
        let refused = AppLocalization.string("Stop the current response before starting voice in this conversation.")
        for change in ["answered", "other chat"] {
            let harness = makeHarness(activeSessionID: "s1")
            harness.appState.turnState = .running
            harness.appState.messages = [pendingApproval()]
            XCTAssertTrue(harness.appState.openChatWaitsOnUserAnswer)
            defer { harness.appState.voiceStartRefreshEndedForTesting = nil }
            harness.appState.voiceStartRefreshEndedForTesting = {
                if change == "answered" {
                    harness.appState.messages[0].approval?.status = .approved
                } else {
                    // s2 waits on the user too, so only the chat's identity
                    // refuses the join (issue 2810).
                    harness.appState.activeSessionId = "s2"
                    harness.appState.turnState = .running
                    harness.appState.messages = [pendingApproval(in: "s2")]
                    XCTAssertTrue(harness.appState.openChatWaitsOnUserAnswer, "s2 waits on the user as well")
                }
            }
            let called = await harness.appState.prepareVoiceConversation(
                profile: nil, startsFreshConversation: false, joinsTurnWaitingOnUser: true
            )
            XCTAssertEqual(called, .failed(refused), change)
            XCTAssertFalse(harness.controller.hasLiveVoiceSession, change)
        }
    }

    /// #4800: a listing that renames the chat's runtime id during the
    /// refresh is still the same chat, told by its stored identity.
    func testAVoiceStartKnowsItsChatByItsStoredIdentity() async {
        let key = { (profile: String, id: String) in ComposerDraftKey(dashboard: nil, profile: profile, sessionID: id) }
        let a = key("default", "run-1"), b = key("default", "run-2")
        XCTAssertTrue(AppState.isSameChatStillOnScreen(before: a, ownerBefore: "stored-1", now: b, ownerNow: "stored-1", sameKeys: false))
        XCTAssertFalse(AppState.isSameChatStillOnScreen(before: a, ownerBefore: "stored-1", now: b, ownerNow: "stored-2", sameKeys: false))
        // A row that gained its stored id meanwhile: its owner moved from
        // the runtime id, and its keys still say it's the chat.
        XCTAssertTrue(AppState.isSameChatStillOnScreen(before: a, ownerBefore: "run-1", now: a, ownerNow: "stored-1", sameKeys: true))
        XCTAssertTrue(AppState.isSameChatStillOnScreen(before: a, ownerBefore: nil, now: b, ownerNow: "stored-1", sameKeys: true))
        XCTAssertFalse(AppState.isSameChatStillOnScreen(before: a, ownerBefore: "stored-1", now: b, ownerNow: nil, sameKeys: false))
        // Another profile listing the same stored id is another chat: its
        // keys decide.
        let other = key("work", "run-1")
        XCTAssertFalse(AppState.isSameChatStillOnScreen(before: a, ownerBefore: "stored-1", now: other, ownerNow: "stored-1", sameKeys: false))

        // The whole start: a listing renames the chat's runtime id during
        // the refresh and drops the old one; the call still starts.
        func row(_ id: String) -> SessionSummary {
            var row = SessionSummary(id: id, alternateIds: [], title: "Plans", model: "Hermes", updatedLabel: "now",
                                     profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil)
            row.storedSessionId = "stored-1"
            return row
        }
        let harness = makeHarness(activeSessionID: "run-1")
        harness.appState.sessions = [row("run-1")]
        defer { harness.appState.voiceStartRefreshEndedForTesting = nil }
        harness.appState.voiceStartRefreshEndedForTesting = {
            harness.appState.sessions = [row("run-2")]
            harness.appState.activeSessionId = "run-2"
        }
        let outcome = await harness.appState.prepareVoiceConversation(
            profile: nil, startsFreshConversation: false, staysInOpenChat: true
        )
        XCTAssertEqual(outcome, .handled)
        XCTAssertTrue(harness.controller.hasLiveVoiceSession)
    }

    /// #4799: voice from the chat's own call button is for the chat it was
    /// tapped in. Another chat opened while the capabilities refresh starts
    /// nothing; without that move, or for callers that don't ask, it starts.
    func testChatCallButtonVoiceStartsNothingAfterTheUserOpensAnotherChat() async {
        // A notification's route opens a chat without moving navigation.
        for (stays, moves, routed, expected) in [
            (true, true, false, AppState.VoiceConversationPrepareOutcome.deferred),
            (true, true, true, .deferred),
            (true, false, false, .handled),
            (false, true, false, .handled),
        ] {
            let harness = makeHarness(activeSessionID: "s1")
            defer { harness.appState.voiceStartRefreshEndedForTesting = nil }
            harness.appState.voiceStartRefreshEndedForTesting = {
                guard moves else { return }
                if !routed { harness.appState.chatNavigationGeneration &+= 1 }
                harness.appState.activeSessionId = "s2"
            }
            let outcome = await harness.appState.prepareVoiceConversation(
                profile: nil, startsFreshConversation: false, staysInOpenChat: stays
            )
            XCTAssertEqual(outcome, expected, "stays \(stays) moves \(moves) routed \(routed)")
            XCTAssertEqual(harness.controller.hasLiveVoiceSession, expected == .handled, "stays \(stays) moves \(moves) routed \(routed)")
        }
    }

    /// A call only joins a turn that waits on the user: one still writing
    /// its reply, or whose card was answered, refuses it as before.
    func testACallFromHermesDoesNotJoinATurnStillWriting() async {
        let harness = makeHarness(activeSessionID: "s1")
        harness.appState.turnState = .running
        harness.appState.messages = [
            ChatMessage(
                id: "approval-1",
                role: .approval,
                content: "Delete the scratch folder?",
                timestamp: "1",
                approval: ApprovalActivity(
                    sessionId: "s1", requestId: "req-1", command: "rm -rf scratch",
                    description: "Delete the scratch folder?", choices: nil, allowPermanent: false,
                    smartDenied: false, status: .approved, choice: "once", error: nil
                )
            ),
        ]
        XCTAssertFalse(harness.appState.openChatWaitsOnUserAnswer)

        let called = await harness.appState.prepareVoiceConversation(
            profile: nil, startsFreshConversation: false, joinsTurnWaitingOnUser: true
        )
        XCTAssertEqual(called, .failed("Stop the current response before starting voice in this conversation."))
        XCTAssertFalse(harness.controller.hasLiveVoiceSession)
    }
}

@MainActor
final class CarPlayVoiceSurfaceGateTests: XCTestCase {
    /// The original privacy case: CarPlay-only Voice listening while the
    /// phone is foreground with its Voice sheet closed. When CarPlay
    /// disconnects, a foreground phone scene must NOT count as an active
    /// Voice surface — capture must be released with no Voice controls
    /// anywhere.
    func testCarPlayDisconnectWithForegroundPhoneButClosedSheetReleasesVoice() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        // Phone foreground (fresh AppState default), Voice sheet closed,
        // CarPlay listening.
        harness.appState.activeSessionId = "session-1"
        harness.controller.beginVoiceTurn(sessionID: "session-1")
        await harness.controller.startListening()
        harness.coordinator.handleConnect(harness.spy)
        XCTAssertTrue(harness.controller.hasLiveVoiceSession)
        let startsBefore = harness.capture.startCount

        harness.coordinator.handleDisconnect()

        XCTAssertFalse(
            harness.controller.hasLiveVoiceSession,
            "no Voice surface remains: the runtime must be released"
        )
        XCTAssertGreaterThanOrEqual(
            harness.capture.stopCount, 1,
            "capture is stopped on the CarPlay-only disconnect"
        )
        XCTAssertEqual(harness.capture.startCount, startsBefore, "capture is never restarted")
        XCTAssertNil(harness.appState.suspendedVoiceConversation)
    }

    /// Ordinary phone Voice must still open and listen after the predicate
    /// change: the gate is false while the sheet is closed, presenting the
    /// sheet re-asserts it, and the sheet's auto-listen reaches the
    /// microphone.
    func testPhoneVoiceOpenReArmsTheGateAndListens() async {
        let harness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = harness.defaults, suite = harness.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.appState.activeSessionId = "session-1"
        // Background/foreground cycle with the sheet closed: under the new
        // predicate the gate ends false (no Voice surface is presenting).
        harness.appState.handleScenePhase(.background)
        harness.appState.handleScenePhase(.active)

        await harness.controller.startListening()
        XCTAssertEqual(
            harness.controller.state, .idle,
            "listening is gated while no Voice surface presents"
        )

        // The user taps Voice: prepare arms the conversation, the sheet
        // presents, the gate is re-asserted, and listen reaches capture.
        let opened = await harness.appState.openVoiceConversation(
            PendingVoiceIntent(profile: nil, startsFreshConversation: false, source: .composer)
        )
        XCTAssertTrue(opened)
        XCTAssertTrue(harness.appState.showVoiceSheet)

        await harness.controller.startListening()
        XCTAssertEqual(harness.controller.state, .listening, "the re-asserted gate lets the sheet's listen work")
        XCTAssertEqual(harness.capture.startCount, 1)
    }

    /// Sheet matrix for the CarPlay disconnect boundary, phone foreground:
    /// sheet open → the phone Voice surface survives the disconnect; sheet
    /// closed → the runtime is released.
    func testPhoneForegroundDisconnectMatrix() async {
        // Sheet OPEN: the phone still presents Voice.
        let openHarness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = openHarness.defaults, suite = openHarness.defaultsSuiteName] in
            openHarness.defaults.removePersistentDomain(forName: openHarness.defaultsSuiteName)
        }
        openHarness.openVoice(session: "session-1")
        await openHarness.controller.startListening()
        openHarness.coordinator.handleConnect(openHarness.spy)
        openHarness.coordinator.handleDisconnect()
        XCTAssertTrue(openHarness.controller.hasLiveVoiceSession, "the phone sheet keeps Voice alive")
        XCTAssertFalse(openHarness.controller.isRuntimeSuspended)
        XCTAssertEqual(openHarness.controller.state, .listening)

        // Sheet CLOSED: nothing presents Voice after the disconnect.
        let closedHarness = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        addTeardownBlock { [defaults = closedHarness.defaults, suite = closedHarness.defaultsSuiteName] in
            closedHarness.defaults.removePersistentDomain(forName: closedHarness.defaultsSuiteName)
        }
        closedHarness.appState.activeSessionId = "session-1"
        closedHarness.controller.beginVoiceTurn(sessionID: "session-1")
        await closedHarness.controller.startListening()
        closedHarness.coordinator.handleConnect(closedHarness.spy)
        closedHarness.coordinator.handleDisconnect()
        XCTAssertFalse(closedHarness.controller.hasLiveVoiceSession, "nothing presents Voice: runtime released")
    }
}

// MARK: - Route policy regression (CarPlay stays conservative)

final class CarPlayVoiceRoutePolicyTests: XCTestCase {
    private func port(_ type: AVAudioSession.Port, name: String) -> VoiceAudioRoutePort {
        VoiceAudioRoutePort(type: type, name: name)
    }

    func testCarPlayAudioOutputIsSpeakerSafeHalfDuplex() {
        let policy = VoiceBargeInRoutePolicy.resolve(
            outputs: [port(.carAudio, name: "Chevy Bolt")],
            inputs: []
        )
        XCTAssertEqual(policy, .speakerSafeHalfDuplex, "the conservative half-duplex policy is preserved for CarPlay")
    }

    func testCarPlayRouteWithCarMicrophoneStaysHalfDuplex() {
        // Even when the car exposes its own microphone input, capture and
        // playback do not form an Apple-managed full-duplex pairing.
        let policy = VoiceBargeInRoutePolicy.resolve(
            outputs: [port(.carAudio, name: "Chevy Bolt")],
            inputs: [port(.carAudio, name: "Chevy Bolt")]
        )
        XCTAssertEqual(policy, .speakerSafeHalfDuplex)
    }

    func testKnownRoutesKeepTheirExistingClassifications() {
        XCTAssertEqual(
            VoiceBargeInRoutePolicy.resolve(outputs: [port(.builtInSpeaker, name: "Speaker")], inputs: []),
            .speakerSafeHalfDuplex,
            "speaker"
        )
        XCTAssertEqual(
            VoiceBargeInRoutePolicy.resolve(outputs: [port(.builtInReceiver, name: "Receiver")], inputs: []),
            .speakerSafeHalfDuplex,
            "receiver"
        )
        XCTAssertEqual(
            VoiceBargeInRoutePolicy.resolve(
                outputs: [port(.bluetoothHFP, name: "AirPods Pro")],
                inputs: [port(.bluetoothHFP, name: "AirPods Pro")]
            ),
            .fullDuplex,
            "paired Bluetooth headset"
        )
        XCTAssertEqual(
            VoiceBargeInRoutePolicy.resolve(outputs: [port(.headphones, name: "Wired")], inputs: []),
            .fullDuplex,
            "wired headset"
        )
    }
}

// MARK: - Voice doubles

// The voice doubles (MockCapture/MockPlayback/MockGateway, SubmitSpy,
// ImmediateVoiceConfigRequester) live in VoiceTestSupport.swift, shared with
// the other Voice/CarPlay/AppState suites. The speech-path signals
// (`waitUntilSpeechStreamOpened`, `waitUntilSubmitted`, `waitForState`)
// replace the fixed settling sleeps this file previously relied on.

// MARK: - #378: picked chat, End, browsing, no phone screen

// Kept in an existing test class: the hosted lane plan caps batches per lane.
@MainActor
extension CarPlayVoiceCoordinatorTests {
    private func choosingChatFirst(_ harness: Harness) throws {
        let defaults = makeScratchDefaults("CarPlayChooseChat")
        let preferences = CarPlayPreferences(defaults: defaults)
        preferences.setChoosesChatFirst(true)
        harness.coordinator.preferencesProvider = { preferences }
    }

    /// With Choose a chat first on, Chats is the first tab, the one
    /// CarPlay opens the tabs on, so landing on it selects nothing later;
    /// turning the setting off mid-drive puts Talk first again.
    func testChooseAChatFirstPutsChatsFirstSoTheTabsOpenOnIt() async throws {
        let harness = makeHarness()
        let defaults = makeScratchDefaults("CarPlayChatsFirst")
        let preferences = CarPlayPreferences(defaults: defaults)
        preferences.setChoosesChatFirst(true)
        harness.coordinator.preferencesProvider = { preferences }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.homeTabReselectDelay = .zero
        // Waits end at once, so a selection would land within the yields below.
        harness.coordinator.homeTabReselectWait = { _ in }
        var selections: [CPTemplate] = []
        harness.coordinator.tabSelector = { _, list in selections.append(list) }
        let home = try XCTUnwrap(harness.coordinator.home)
        XCTAssertTrue(home.tabBar.templates.first === home.chats)
        XCTAssertEqual(home.tabBar.templates.map(\.tabTitle), ["Chats", "Talk", "Jobs", "Voice"])

        harness.coordinator.showChats()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(harness.coordinator.showsChatsTab)
        XCTAssertTrue(selections.isEmpty, "CarPlay already opens on Chats")

        preferences.setChoosesChatFirst(false)
        XCTAssertEqual(home.tabBar.templates.map(\.tabTitle), ["Talk", "Chats", "Jobs", "Voice"])
        harness.coordinator.handleDisconnect()
    }

    func testEndClosesTheConversationAndBringsTheChatListBack() async throws {
        let harness = makeHarness()
        try choosingChatFirst(harness)
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        harness.coordinator.endTapped()
        for _ in 0..<200 where !harness.coordinator.isBrowsing { await Task.yield() }

        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "End closes the conversation")
        XCTAssertTrue(harness.coordinator.showsChatsTab, "the driver can pick another chat")
        let list = try XCTUnwrap(harness.coordinator.home?.chats)
        XCTAssertEqual((list.sections.first?.items.first as? CPListItem)?.text, "New voice chat")
    }

    func testEndGoesHomeToTalkWithoutChooseAChatFirst() async throws {
        let harness = makeHarness()
        harness.openVoice(session: "session-1")
        await harness.controller.startListening()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        harness.coordinator.endTapped()
        for _ in 0..<200 where !harness.coordinator.isBrowsing { await Task.yield() }

        XCTAssertTrue(harness.coordinator.isBrowsing, "End takes the driver home")
        XCTAssertEqual(harness.coordinator.selectedTab, .talk, "on Talk, where Listen and New voice chat are")
    }

    func testEndWhileWaitingForHermesStartsNothingAndShowsReady() async throws {
        let harness = makeHarness(connected: false)
        harness.appState.activeSessionId = "existing-session"
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        // Hermes never answers until the wait is cancelled.
        harness.coordinator.connectionWaiter = { _ in
            while !Task.isCancelled { await Task.yield() }
            return false
        }
        let generation = harness.coordinator.connectionGeneration
        let listen = Task { await harness.coordinator.performStartListeningTurn(generation: generation) }
        for _ in 0..<200 where harness.activations.last != .processing { await Task.yield() }
        XCTAssertEqual(harness.activations.last, .processing, "the car shows Hermes being reached")

        harness.coordinator.endTapped()
        await listen.value

        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "nothing starts after End")
        XCTAssertEqual(harness.activations.last, .ready, "End leaves the car at Ready, not Error")
    }

    func testAConversationStartingWhileBrowsingBringsTheVoiceScreenBack() async throws {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.showChats()
        XCTAssertTrue(harness.coordinator.isBrowsing)

        let presents = harness.spy.voiceRootCount

        // Thinking alone (a call ending passes through it) leaves the home.
        harness.coordinator.handleControllerState(.thinking)
        XCTAssertEqual(harness.spy.voiceRootCount, presents)

        // A call started on the phone is listening.
        harness.coordinator.handleControllerState(.listening)

        XCTAssertEqual(harness.spy.voiceRootCount, presents + 1, "the car shows the running call without a tap")
        XCTAssertFalse(harness.coordinator.isBrowsing)
        await harness.coordinator.waitForPresentation()
        XCTAssertEqual(harness.coordinator.lastActivatedState, .listening, "opening on the state it missed")
    }

    /// A start from the car always puts the voice screen up before the
    /// microphone opens; a start on the phone now does too, instead of
    /// waiting until it is already listening under the chat list.
    func testAConversationStartingOnThePhoneShowsTheVoiceScreenBeforeTheMicrophoneOpens() async throws {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.showChats()
        XCTAssertTrue(harness.coordinator.isBrowsing)
        let presents = harness.spy.voiceRootCount

        harness.coordinator.conversationStartingOnPhone(in: harness.appState)

        XCTAssertEqual(harness.spy.voiceRootCount, presents + 1, "the voice screen is up before any state arrives")
        XCTAssertFalse(harness.coordinator.isBrowsing)

        // Already on the voice screen: nothing more to do.
        harness.coordinator.conversationStartingOnPhone(in: harness.appState)
        XCTAssertEqual(harness.spy.voiceRootCount, presents + 1)
    }

    func testAPhoneStartForAnotherAppStateOrWithNoCarLeavesTheCarAlone() async throws {
        let harness = makeHarness()
        let other = Self.makeSharedHarness()
        addTeardownBlock { [defaults = other.defaults, suite = other.defaultsSuiteName] in
            defaults.removePersistentDomain(forName: suite)
        }
        harness.coordinator.conversationStartingOnPhone(in: harness.appState)
        XCTAssertEqual(harness.spy.voiceRootCount, 0, "no car connected")

        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.showChats()
        let presents = harness.spy.voiceRootCount

        harness.coordinator.conversationStartingOnPhone(in: other.appState)

        XCTAssertEqual(harness.spy.voiceRootCount, presents, "only the app state the car is bound to")
        XCTAssertTrue(harness.coordinator.isBrowsing)
    }

    /// A Browse that lands while new controls replace the voice screen
    /// mid-turn still sees the turn, and does nothing.
    func testBrowseDuringAReplacementMidTurnDoesNothing() async throws {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.handleControllerState(.listening)
        harness.spy.completesImmediately = false
        var changed = harness.coordinator.controls
        changed.isMicrophoneMuted.toggle()
        harness.coordinator.updateControls(changed)

        harness.coordinator.showHome(tab: .jobs)
        XCTAssertFalse(harness.coordinator.isBrowsing, "the replacement opens on Listening")
        XCTAssertEqual(harness.coordinator.pendingPresentationState, .listening)
        harness.spy.completeParkedInstall(success: true, error: nil)
        await harness.coordinator.waitForPresentation()
        XCTAssertTrue(harness.coordinator.isTemplatePresented)
        XCTAssertNil(harness.coordinator.selectedTab)
    }

    func testATabAppearingDoesNotEndBrowsing() async throws {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.showChats()
        let home = try XCTUnwrap(harness.coordinator.home)

        harness.coordinator.handleTemplateDidAppear(home.chats)
        harness.coordinator.handleTemplateDidAppear(home.tabBar)
        XCTAssertTrue(harness.coordinator.isBrowsing, "only a conversation or a chat pick brings the voice screen back")
    }

    /// A Home tap while the voice screen is still on its way: it is put
    /// away as soon as it lands, and the next one opens on the state it
    /// missed.
    func testHomeBeforeTheVoiceScreenLandsPutsItAwayWhenItDoes() async throws {
        let harness = makeHarness()
        harness.spy.completesImmediately = false
        harness.coordinator.handleConnect(harness.spy)
        harness.coordinator.showHome(tab: .jobs)
        XCTAssertTrue(harness.coordinator.isBrowsing)
        XCTAssertEqual(harness.spy.homeRootCount, 0, "nothing on the car to replace yet")

        harness.spy.completeParkedInstall(success: true, error: nil)
        for _ in 0..<50 where harness.spy.homeRootCount == 0 { await Task.yield() }
        XCTAssertEqual(harness.spy.homeRootCount, 1, "replaced once it landed")
        XCTAssertFalse(harness.coordinator.isTemplatePresented)
    }

    func testCarPlayWithoutAPhoneScreenRecoversTheConnectionItself() async {
        let harness = makeHarness()
        harness.coordinator.phoneScreenProvider = { false }
        XCTAssertTrue(harness.appState.isSceneActive, "the launch value")

        harness.coordinator.handleConnect(harness.spy)

        XCTAssertFalse(harness.appState.isSceneActive, "the phone screen isn't up, so CarPlay owns reconnecting")
        XCTAssertTrue(harness.appState.hasActiveVoiceSurface, "CarPlay still presents Voice")
    }

    func testAPhoneScreenInTheForegroundIsLeftAlone() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        XCTAssertTrue(harness.appState.isSceneActive)
    }

    func testANewChatIsNoLongerThePickedChat() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        let row = CarPlayChatRow(sessionID: "missing", storedSessionID: nil, title: "Chat", detail: "")
        await harness.coordinator.performOpenChat(row, generation: harness.coordinator.connectionGeneration)
        XCTAssertEqual(harness.coordinator.chosenChat, row, "the pick is remembered")

        await harness.coordinator.performStartNewChat(generation: harness.coordinator.connectionGeneration)

        XCTAssertNil(harness.coordinator.chosenChat)
    }
}

/// Capability requester that holds its first request until released (a
/// prepare still on its way) and answers the rest at once with full support.
@MainActor
final class HeldOnceVoiceConfigRequester: VoiceConfigurationRequesting {
    private let answers = ImmediateVoiceConfigRequester(mode: .fullSupport)
    private var held: CheckedContinuation<Void, Never>?
    private var didHold = false
    var isHolding: Bool { held != nil }

    func requestJSON(path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        if !didHold {
            didHold = true
            await withCheckedContinuation { held = $0 }
        }
        return try await answers.requestJSON(path: path, method: method, body: body)
    }

    func release() {
        held?.resume()
        held = nil
    }
}

// MARK: "See your iPhone" shows the failure on the phone

@MainActor
extension CarPlayVoiceCoordinatorTests {
    func testAFailureTheCarCannotNameShowsOnThePhone() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        harness.coordinator.handleControllerState(.failed("Hermes didn't answer."))

        XCTAssertEqual(harness.activations.last, .error)
        XCTAssertNil(harness.coordinator.controls.errorIssue, "the car says only \"See your iPhone\"")
        XCTAssertEqual(harness.appState.pinSyncNotice?.message, "Hermes didn't answer.", "so the phone says what went wrong")

        harness.coordinator.handleControllerState(.idle)
        XCTAssertNil(harness.appState.pinSyncNotice, "the car moved on, so the phone stops showing it")
    }

    func testMovingOnLeavesAnotherErrorOnThePhone() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.handleControllerState(.failed("Hermes didn't answer."))
        harness.appState.showNotice("Couldn't pin the chat.", systemImage: "pin")

        harness.coordinator.handleControllerState(.idle)

        XCTAssertEqual(harness.appState.pinSyncNotice?.message, "Couldn't pin the chat.")
    }

    func testAFailureWithNothingToSayClearsAnEarlierOne() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.handleControllerState(.failed("Hermes didn't answer."))

        harness.coordinator.handleControllerState(.failed(""))

        XCTAssertNil(harness.appState.pinSyncNotice, "the earlier failure isn't this one")
    }

    func testAFailureWhileThePhoneIsOffScreenShowsWhenItComesOn() async {
        let harness = makeHarness()
        harness.coordinator.phoneScreenProvider = { false }
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        harness.coordinator.handleControllerState(.failed("Hermes didn't answer."))
        XCTAssertNil(harness.appState.pinSyncNotice, "a notice nobody sees would run out unseen")
        XCTAssertEqual(harness.appState.carPlayFailureForPhone, "Hermes didn't answer.")

        harness.appState.presentCarPlayFailureIfWaiting()
        XCTAssertEqual(harness.appState.pinSyncNotice?.message, "Hermes didn't answer.")
        XCTAssertNil(harness.appState.carPlayFailureForPhone)
    }

    func testAnInterruptedConversationPutsNothingOnThePhone() async {
        let harness = await interruptedConversation()
        defer { harness.coordinator.handleDisconnect() }
        XCTAssertNil(harness.appState.pinSyncNotice, "it resumes on its own")
        XCTAssertNil(harness.appState.carPlayFailureForPhone)
    }

    func testAFailureTheCarNamesLeavesThePhoneAlone() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.appState.isConnected = false

        harness.coordinator.handleControllerState(.failed("Not connected."))

        XCTAssertEqual(harness.coordinator.controls.errorIssue, .notConnected, "the car names the fix itself")
        XCTAssertNil(harness.appState.pinSyncNotice)
    }

    func testANamedFixReplacesAnEarlierFailureOnThePhone() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.coordinator.handleControllerState(.failed("Hermes didn't answer."))
        harness.appState.isConnected = false

        harness.coordinator.handleControllerState(.failed("Not connected."))

        XCTAssertEqual(harness.coordinator.controls.errorIssue, .notConnected)
        XCTAssertNil(harness.appState.pinSyncNotice, "the car says what to fix now")
    }

    func testAGPTLiveCallThatFailsInTheCarShowsWhyOnThePhone() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        let client = FakeGPTLiveClient()
        client.availabilityResult = .failure(URLError(.timedOut))
        harness.appState.gptLiveController = GPTLiveConversationController(
            makeSession: { _ in FakeGPTLiveSessionControl() },
            availability: { try await client.availability() },
            briefing: { "[rules]" },
            supervisor: harness.appState.voiceBackgroundJobSupervisor,
            requestPermission: { true }
        )
        harness.coordinator.selectVoiceMode(.gptLive)
        XCTAssertEqual(harness.coordinator.observedVoiceMode, .gptLive)
        // The mode's controls rebuild the car's template; Error shows on
        // the new one once it is presented.
        await harness.coordinator.waitForPresentation()

        await harness.appState.gptLiveController.start()

        guard case .failed(let message) = harness.appState.gptLiveController.phase else {
            return XCTFail("the call failed: \(harness.appState.gptLiveController.phase)")
        }
        XCTAssertEqual(harness.activations.last, .error)
        XCTAssertEqual(harness.appState.pinSyncNotice?.message, message)
    }

    /// A live call picked from the chat list doesn't wait on the phone
    /// showing its chat: a slow open left the car on Ready, and the pick
    /// looked like it did nothing (#1362).
    func testALiveCallPickedFromTheChatListStartsWhileThePhoneIsSlowToOpenIt() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        harness.appState.gptLiveController = GPTLiveConversationController(
            makeSession: { _ in FakeGPTLiveSessionControl() },
            availability: { try await FakeGPTLiveClient().availability() },
            briefing: { "[rules]" },
            supervisor: harness.appState.voiceBackgroundJobSupervisor,
            requestPermission: { true }
        )
        harness.coordinator.selectVoiceMode(.gptLive)
        await harness.coordinator.waitForPresentation()
        var held: CheckedContinuation<AppState.SessionOpenOutcome, Never>?
        harness.coordinator.chatOpener = { _, _ in
            await withCheckedContinuation { held = $0 }
        }
        harness.coordinator.liveChatOpenWait = .milliseconds(20)
        let row = CarPlayChatRow(sessionID: "slow", storedSessionID: nil, title: "Slow", detail: "")

        await harness.coordinator.performOpenChat(row, generation: harness.coordinator.connectionGeneration)

        XCTAssertNotNil(held, "the phone is still opening the chat")
        XCTAssertTrue(harness.appState.gptLiveController.isActive, "the call started anyway")
        XCTAssertTrue(harness.activations.contains(.processing), "\(harness.activations)")
        held?.resume(returning: .opened)
        harness.appState.closeGPTLiveConversation()
        harness.coordinator.handleDisconnect()
    }

    /// Classic Voice talks in the open chat, so it waits for the open, with
    /// the car on Thinking meanwhile; an open another navigation took over
    /// leaves the car on Ready, not Thinking (#1362).
    func testAClassicChatPickShowsThinkingWhileTheChatOpens() async {
        let harness = makeHarness()
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()
        var held: CheckedContinuation<AppState.SessionOpenOutcome, Never>?
        var opens = 0
        harness.coordinator.chatOpener = { _, _ in
            opens += 1
            return await withCheckedContinuation { held = $0 }
        }
        let row = CarPlayChatRow(sessionID: "picked", storedSessionID: nil, title: "Picked", detail: "")

        let pick = Task { @MainActor in
            await harness.coordinator.performOpenChat(row, generation: harness.coordinator.connectionGeneration)
        }
        for _ in 0..<500 where held == nil { await Task.yield() }
        XCTAssertEqual(harness.activations.last, .processing, "\(harness.activations)")

        held?.resume(returning: .superseded)
        held = nil
        for _ in 0..<500 where opens < 2 || held == nil { await Task.yield() }
        held?.resume(returning: .superseded)
        await pick.value

        XCTAssertEqual(opens, 2, "the driver's pick is tried once more")
        XCTAssertEqual(harness.activations.last, .ready, "\(harness.activations)")
    }
}

// MARK: - Handlers on the main thread

extension CarPlayVoiceTemplateFactoryTests {
    /// CarPlay called the voice template's End from a dispatch worker on
    /// iOS 26, and ending the call ran SwiftUI's update on that worker's
    /// 512 KB stack until it overflowed: every template handler reaches the
    /// app on the main thread.
    func testATemplateHandlerCalledOffTheMainThreadRunsOnTheMainThread() async {
        let ran = expectation(description: "handler ran")
        var ranOnMain: Bool?
        DispatchQueue.global().async {
            CarPlayMainThread.run {
                ranOnMain = Thread.isMainThread
                ran.fulfill()
            }
        }
        await fulfillment(of: [ran], timeout: 5)
        XCTAssertEqual(ranOnMain, true)
    }

    func testATemplateHandlerOnTheMainThreadRunsAtOnce() {
        var ran = false
        CarPlayMainThread.run { ran = true }
        XCTAssertTrue(ran, "a tap on the main thread acts in the same turn")
    }

    /// The handler CarPlay holds, not just the helper: a chat row tapped
    /// from CarPlay's worker opens the chat on the main thread.
    func testAChatRowTappedOffTheMainThreadOpensOnTheMainThread() async throws {
        let opened = expectation(description: "chat opened")
        var openedOnMain: Bool?
        let list = CarPlayChatList(
            pinned: [],
            recent: [CarPlayChatRow(sessionID: "r", storedSessionID: nil, title: "Recent chat", detail: "now")]
        )
        let sections = CarPlayBrowseTemplateFactory.chatSections(
            chats: list,
            handlers: CarPlayBrowseHandlers(openChat: { _ in
                openedOnMain = Thread.isMainThread
                opened.fulfill()
            })
        )
        let row = try XCTUnwrap(sections.last?.items.first as? CPListItem)
        DispatchQueue.global().async { row.handler?(row, {}) }
        await fulfillment(of: [opened], timeout: 5)
        XCTAssertEqual(openedOnMain, true)
    }

    /// A tap on the main thread waits behind one CarPlay already queued
    /// from its worker, so End then Listen never runs as Listen then End.
    func testAMainThreadTapNeverOvertakesAQueuedOne() async {
        var order: [String] = []
        let queuedEnd = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            CarPlayMainThread.run { order.append("end") }
            queuedEnd.signal()
        }
        queuedEnd.wait()
        let ran = expectation(description: "both ran")
        CarPlayMainThread.run {
            order.append("listen")
            ran.fulfill()
        }
        XCTAssertEqual(order, [], "the main-thread tap waits its turn")
        await fulfillment(of: [ran], timeout: 5)
        XCTAssertEqual(order, ["end", "listen"])
    }

    /// Issue 3284: a far agent's chat read that keeps bringing nothing back
    /// is tried again after 10 s, then 30 s, then once a minute.
    func testAFarAgentsEmptyChatReadBacksOffToOnceAMinute() {
        XCTAssertEqual(CarPlayVoiceCoordinator.farChatsRetryDelay(afterFailures: 1), .seconds(10))
        XCTAssertEqual(CarPlayVoiceCoordinator.farChatsRetryDelay(afterFailures: 2), .seconds(30))
        XCTAssertEqual(CarPlayVoiceCoordinator.farChatsRetryDelay(afterFailures: 3), .seconds(60))
        XCTAssertEqual(CarPlayVoiceCoordinator.farChatsRetryDelay(afterFailures: 40), .seconds(60), "capped")
    }
}

@MainActor
extension CarPlayVoiceCoordinatorTests {
    func testTemplateDidDisappearKeepsCallAliveOnAppSwitchAndEndsCallWhenRemovedFromStack() async throws {
        let harness = makeHarness()
        harness.appState.activeSessionId = "existing-session"
        harness.coordinator.handleConnect(harness.spy)
        await harness.coordinator.waitForPresentation()

        XCTAssertEqual(harness.spy.voiceRootCount, 1)
        XCTAssertFalse(harness.coordinator.isBrowsing)
        let activeTemplate = try XCTUnwrap(harness.coordinator.template)

        let generation = harness.coordinator.connectionGeneration
        await harness.coordinator.establishVoice(generation: generation)
        XCTAssertTrue(harness.controller.hasLiveVoiceSession)

        // Switching to Apple Maps or CarPlay Home/Dashboard fires
        // templateDidDisappear while the voice template stays on `templates`.
        // The active call and template state must survive untouched.
        harness.coordinator.handleTemplateDidDisappear(activeTemplate)

        XCTAssertFalse(harness.coordinator.isBrowsing, "app switch must not return to browsing")
        XCTAssertTrue(harness.coordinator.isTemplatePresented)
        XCTAssertTrue(harness.controller.hasLiveVoiceSession, "switching to Maps/Dashboard must not kill an active call")

        // If CarPlay removes the voice template from `templates`, the active call ends.
        harness.spy.simulateTemplateRemovedFromStack(activeTemplate)
        harness.coordinator.handleTemplateDidDisappear(activeTemplate)

        XCTAssertTrue(harness.coordinator.isBrowsing)
        XCTAssertFalse(harness.coordinator.isTemplatePresented)
        XCTAssertFalse(harness.controller.hasLiveVoiceSession, "removing the voice template from the stack ends the active call")

        // Starting a new voice chat afterward cleanly installs a fresh root voice template.
        let voiceRootsBefore = harness.spy.voiceRootCount
        harness.coordinator.startNewVoiceChat()
        await harness.coordinator.waitForPresentation()
        XCTAssertEqual(harness.spy.voiceRootCount, voiceRootsBefore + 1)
        XCTAssertFalse(harness.coordinator.isBrowsing)
    }

    func testJobRowsCapToTwelvePrioritizingNeedsInputAndActiveJobs() {
        var jobs: [VoiceBackgroundJob] = []
        jobs.append(VoiceBackgroundJob(id: UUID(), title: "Needs input old", instructions: "x", status: .needsInput, startedAt: Date(timeIntervalSince1970: 1)))
        jobs.append(VoiceBackgroundJob(id: UUID(), title: "Running old", instructions: "x", status: .running, startedAt: Date(timeIntervalSince1970: 2)))
        jobs.append(VoiceBackgroundJob(id: UUID(), title: "Starting old", instructions: "x", status: .starting, startedAt: Date(timeIntervalSince1970: 3)))
        for index in 4...18 {
            jobs.append(VoiceBackgroundJob(id: UUID(), title: "Done \(index)", instructions: "x", status: .finished, startedAt: Date(timeIntervalSince1970: TimeInterval(index))))
        }

        let rows = CarPlayBrowse.jobRows(from: jobs, limit: 12)
        XCTAssertEqual(rows.count, 12)
        let titles = Set(rows.map(\.title))
        XCTAssertTrue(titles.contains("Needs input old"), ".needsInput must not be evicted by newer settled jobs")
        XCTAssertTrue(titles.contains("Running old"), "active running job must not be evicted")
        XCTAssertTrue(titles.contains("Starting old"), "active starting job must not be evicted")
        XCTAssertTrue(titles.contains("Done 18"), "most recent settled jobs fill remaining slots")
        XCTAssertFalse(titles.contains("Done 4"), "oldest settled jobs are evicted first")
    }

    func testVoiceSectionsCapAgentsWithinTwelveKeepingSelectedAgentPinnedWithOriginalIndex() throws {
        let modes = CarPlayBrowse.modeRows(current: .classic) // 6 modes
        let agents = (0..<10).map { index in
            CarPlayOptionRow(title: "Agent \(index)", isSelected: index == 8)
        }
        var selectedIndex: Int?
        let sections = CarPlayBrowseTemplateFactory.voiceSections(
            modes: modes,
            agents: agents,
            handlers: CarPlayBrowseHandlers(selectAgent: { selectedIndex = $0 }),
            limit: 12
        )

        let totalItems = sections.reduce(0) { $0 + $1.items.count }
        XCTAssertEqual(totalItems, 12, "modes + agents stay within CarPlay's 12-item driving cap")
        let agentItems = try XCTUnwrap(sections.last?.items as? [CPListItem])
        XCTAssertEqual(agentItems.count, 6)
        XCTAssertEqual(agentItems.map(\.text), ["Agent 0", "Agent 1", "Agent 2", "Agent 3", "Agent 4", "Agent 8"])

        let pinned = try XCTUnwrap(agentItems.last)
        pinned.handler?(pinned, {})
        XCTAssertEqual(selectedIndex, 8, "tapping the pinned agent selects its original index in listedAgents")
    }

    func testSignedOutCarPlayShowsSignInGuidanceAndShortCircuitsWait() async throws {
        let harness = makeHarness(connected: false)
        // Fresh signed-out AppState: connection == nil, showLogin == true.
        XCTAssertNil(harness.appState.connection)
        XCTAssertTrue(harness.appState.showLogin)

        XCTAssertEqual(
            CarPlayVoiceCoordinator.setupIssue(in: harness.appState, mode: .classic, isMicrophoneDenied: false),
            .notSignedIn
        )
        for title in VoiceSetupIssue.notSignedIn.carPlayTitleVariants {
            XCTAssertLessThanOrEqual(title.count, 40)
        }

        // awaitConnection must return immediately rather than waiting out the timeout.
        let started = ContinuousClock.now
        let connected = await CarPlayVoiceCoordinator.awaitConnection(of: harness.appState, timeout: .seconds(5))
        let elapsed = ContinuousClock.now - started
        XCTAssertFalse(connected)
        XCTAssertLessThan(elapsed, .seconds(1), "signed-out wait short-circuits immediately")

        // Chats tab shows sign-in guidance instead of spinning "Connecting…".
        harness.coordinator.handleConnect(harness.spy)
        harness.coordinator.showChats()
        let list = try XCTUnwrap(harness.coordinator.home?.chats)
        let texts = list.sections.flatMap { $0.items.compactMap { ($0 as? CPListItem)?.text } }
        XCTAssertEqual(texts, [
            AppLocalization.string("New voice chat"),
            AppLocalization.string("Sign in to Conduit on your iPhone", table: .voice),
        ])
    }
}
