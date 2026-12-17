//
//  RichCardTests+Floating.swift
//  ConduitTests
//
//  Floating live cards (hermes-conduit#4702): corner snapping, PiP frame
//  throttling, pixel-buffer creation, live update matching across runtime and
//  durable chat IDs, pause/resume coalescing, and sign-out cleanup.
//

import CoreMedia
import CryptoKit
import UIKit
import XCTest
@testable import Conduit

extension AppStateVoiceCapabilityTests {
    func testFloatingLiveCardThrottleCoalescesRoutineUpdatesAndFlushesUrgentTransitions() throws {
        var throttle = FloatingLiveCardThrottle(interval: 1.0)
        let t0 = Date(timeIntervalSince1970: 1_000)

        XCTAssertEqual(throttle.offer(at: t0), .now, "first frame renders immediately")
        XCTAssertFalse(throttle.holdsPending)

        XCTAssertEqual(throttle.offer(at: t0.addingTimeInterval(0.2)), .at(t0.addingTimeInterval(1.0)))
        XCTAssertTrue(throttle.holdsPending)
        XCTAssertFalse(throttle.consumeDue(at: t0.addingTimeInterval(0.9)))
        XCTAssertTrue(throttle.consumeDue(at: t0.addingTimeInterval(1.0)))
        XCTAssertFalse(throttle.holdsPending)

        // Urgent transition bypasses the interval.
        XCTAssertEqual(throttle.offer(at: t0.addingTimeInterval(1.1), urgent: true), .now)
        XCTAssertFalse(throttle.holdsPending)

        // Monotonic wake marks pending frame rendered even if wall clock moved backward.
        XCTAssertEqual(throttle.offer(at: t0.addingTimeInterval(1.2)), .at(t0.addingTimeInterval(2.1)))
        XCTAssertTrue(throttle.holdsPending)
        throttle.markRendered(at: t0.addingTimeInterval(0.5))
        XCTAssertFalse(throttle.holdsPending)

        // Status moving to done or problem is urgent.
        let running = try XCTUnwrap(RichCard.cards(raw: [["type": "status", "live": "build", "status": ["state": "Building", "phase": "active"]]]).first)
        let stillRunning = try XCTUnwrap(RichCard.cards(raw: [["type": "status", "live": "build", "status": ["state": "Testing", "phase": "active"]]]).first)
        let done = try XCTUnwrap(RichCard.cards(raw: [["type": "status", "live": "build", "status": ["state": "Deployed", "phase": "done"]]]).first)
        let failed = try XCTUnwrap(RichCard.cards(raw: [["type": "status", "live": "build", "status": ["state": "Failed", "phase": "problem"]]]).first)
        XCTAssertFalse(FloatingLiveCardThrottle.isUrgent(from: running, to: stillRunning))
        XCTAssertTrue(FloatingLiveCardThrottle.isUrgent(from: running, to: done))
        XCTAssertTrue(FloatingLiveCardThrottle.isUrgent(from: running, to: failed))
    }

    func testFloatingCardCornerSnapsToNearestQuadrant() {
        let size = CGSize(width: 400, height: 800)
        XCTAssertEqual(FloatingCardCorner.nearest(to: CGPoint(x: 80, y: 120), in: size), .topLeading)
        XCTAssertEqual(FloatingCardCorner.nearest(to: CGPoint(x: 340, y: 120), in: size), .topTrailing)
        XCTAssertEqual(FloatingCardCorner.nearest(to: CGPoint(x: 80, y: 650), in: size), .bottomLeading)
        XCTAssertEqual(FloatingCardCorner.nearest(to: CGPoint(x: 340, y: 650), in: size), .bottomTrailing)
    }

    @MainActor
    func testFloatingLiveCardControllerTracksUpdatesPauseAndSignOut() throws {
        let controller = FloatingLiveCardController()
        let dashboardA = UUID()
        let dashboardB = UUID()

        let nonLive = try XCTUnwrap(RichCard.cards(raw: [["type": "status", "status": ["state": "Idle"]]]).first)
        controller.float(nonLive, dashboardID: dashboardA, profile: "default", sessionID: "rt-1")
        XCTAssertNil(controller.active, "only live cards may float")

        let step1 = try XCTUnwrap(RichCard.cards(raw: [["type": "status", "title": "Deploy", "live": "deploy", "status": ["state": "Step 1", "phase": "active"]]]).first)
        let step2 = try XCTUnwrap(RichCard.cards(raw: [["type": "status", "title": "Deploy", "live": "deploy", "status": ["state": "Step 2", "phase": "active"]]]).first)
        let step3 = try XCTUnwrap(RichCard.cards(raw: [["type": "status", "title": "Deploy", "live": "deploy", "status": ["state": "Done", "phase": "done"]]]).first)
        let otherLive = try XCTUnwrap(RichCard.cards(raw: [["type": "status", "title": "Other", "live": "other", "status": ["state": "Other"]]]).first)

        controller.float(step1, dashboardID: dashboardA, profile: "default", sessionID: "rt-1", sessionIDs: ["rt-1"], chatTitle: "Deploy chat")
        XCTAssertEqual(controller.active?.card.status?.state, "Step 1")
        XCTAssertTrue(controller.isFloating(liveName: "deploy", dashboardID: dashboardA, sessionIDs: ["rt-1"]))

        // Unrelated chat, dashboard, or live name does not overwrite.
        controller.updateIfMatching(cards: [step2], dashboardID: dashboardB, profile: "default", sessionIDs: ["rt-1"])
        controller.updateIfMatching(cards: [step2], dashboardID: dashboardA, profile: "other", sessionIDs: ["rt-1"])
        controller.updateIfMatching(cards: [step2], dashboardID: dashboardA, profile: "default", sessionIDs: ["rt-other"])
        controller.updateIfMatching(cards: [otherLive], dashboardID: dashboardA, profile: "default", sessionIDs: ["rt-1"])
        XCTAssertEqual(controller.active?.card.status?.state, "Step 1")

        // Matching chat after disjoint runtime -> durable rotation via alias matcher learns durable id.
        controller.updateIfMatching(
            cards: [step2],
            dashboardID: dashboardA,
            profile: "default",
            sessionIDs: ["durable-1"],
            sameChat: { known, incoming in known == "rt-1" && incoming == "durable-1" }
        )
        XCTAssertEqual(controller.active?.card.status?.state, "Step 2")
        XCTAssertTrue(controller.active?.sessionIDs.contains("durable-1") == true)
        XCTAssertFalse(controller.isFloating(liveName: "deploy", dashboardID: dashboardA, sessionIDs: ["other-chat"]))
        XCTAssertTrue(controller.isFloating(liveName: "deploy", dashboardID: dashboardA, sessionIDs: ["durable-1"]))

        // Pause holds incoming updates until resumed, even by durable id alone.
        controller.setPaused(true)
        controller.updateIfMatching(cards: [step3], dashboardID: dashboardA, profile: "default", sessionIDs: ["durable-1"])
        XCTAssertEqual(controller.active?.card.status?.state, "Step 2")
        controller.setPaused(false)
        XCTAssertEqual(controller.active?.card.status?.state, "Done")

        // Clearing another dashboard keeps this one; clearing its dashboard dismisses it.
        controller.clearForDashboard(dashboardB)
        XCTAssertNotNil(controller.active)
        controller.clearForDashboard(dashboardA)
        XCTAssertNil(controller.active)

        // Toggle float opens then closes.
        controller.toggleFloat(step1, dashboardID: dashboardA, profile: "default", sessionID: "rt-1")
        XCTAssertNotNil(controller.active)
        controller.toggleFloat(step1, dashboardID: dashboardA, profile: "default", sessionID: "rt-1")
        XCTAssertNil(controller.active)
    }

    func testFloatingLiveCardPixelBufferCreatesValidDisplayImmediatelySampleBuffer() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 80)).image { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        }
        let sample = try XCTUnwrap(FloatingLiveCardPixelBuffer.makeSampleBuffer(from: image))
        let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
        let dims = CMVideoFormatDescriptionGetDimensions(format)
        XCTAssertGreaterThan(dims.width, 0)
        XCTAssertGreaterThan(dims.height, 0)
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        XCTAssertEqual(attachments?.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool, true)
    }

    @MainActor
    func testFloatingLiveCardPausedStateReadsSafelyOffMainThread() async throws {
        let controller = FloatingLiveCardController()
        let card = try XCTUnwrap(RichCard.cards(raw: [["type": "status", "title": "Deploy", "live": "deploy", "status": ["state": "Step 1"]]]).first)
        controller.float(card, dashboardID: UUID(), profile: "default", sessionID: "rt-1")
        let initialPaused = await Task.detached { controller.isPlaybackPausedThreadSafe }.value
        XCTAssertFalse(initialPaused)

        controller.setPaused(true)
        let afterPause = await Task.detached { controller.isPlaybackPausedThreadSafe }.value
        XCTAssertTrue(afterPause)

        controller.dismiss()
        let afterDismiss = await Task.detached { controller.isPlaybackPausedThreadSafe }.value
        XCTAssertFalse(afterDismiss)
    }

    @MainActor
    func testAppStateHandleStreamEventUpdatesFloatingCardForIdleAndBackgroundChats() throws {
        let appState = AppState()
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }
        appState.activeSessionId = "chat-b"
        let initial = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Deploy",
            "live": "deploy",
            "status": ["state": "Step 1", "phase": "active"],
        ]]).first)
        appState.floatingLiveCard.float(
            initial,
            dashboardID: appState.activeDashboardID,
            profile: appState.activeProfile,
            sessionID: "chat-a",
            sessionIDs: ["chat-a"]
        )
        XCTAssertTrue(appState.isFloatingLiveCardActive)

        // 1) Idle non-active chat updates the floating card via handleStreamEvent.
        let step2Output = #"{"ok":true,"cards":[{"type":"status","title":"Deploy","live":"deploy","status":{"state":"Step 2","phase":"active"}}]}"#
        appState.handleStreamEvent(
            .toolComplete(sessionId: "chat-a", toolName: "conduit_show", toolOutput: step2Output, toolID: "tc-1")
        )
        XCTAssertEqual(appState.floatingLiveCard.active?.card.status?.state, "Step 2")

        // 2) A chat followed in backgroundChats (left mid-reply) also updates the floating card.
        appState.backgroundChats = [
            BackgroundChat(
                sessionIDs: ["chat-a"],
                durableSessionID: "chat-a",
                title: "Deploy",
                dashboardID: appState.activeDashboardID ?? UUID(),
                profile: appState.activeProfile,
                isBotChat: false,
                rows: [],
                streamingText: "Working"
            )
        ]
        let step3Output = #"{"ok":true,"cards":[{"type":"status","title":"Deploy","live":"deploy","status":{"state":"Done","phase":"done"}}]}"#
        appState.handleStreamEvent(
            .toolComplete(sessionId: "chat-a", toolName: "conduit_show", toolOutput: step3Output, toolID: "tc-2")
        )
        XCTAssertEqual(appState.floatingLiveCard.active?.card.status?.state, "Done")

        // 3) An unrelated chat sharing the same live name must NOT overwrite the floated card,
        // even while the floated chat is open on screen with a canonical durable ID.
        appState.activeSessionId = "chat-a"
        let foreignOutput = #"{"ok":true,"cards":[{"type":"status","title":"Deploy","live":"deploy","status":{"state":"Hijacked","phase":"problem"}}]}"#
        appState.handleStreamEvent(
            .toolComplete(sessionId: "chat-foreign", toolName: "conduit_show", toolOutput: foreignOutput, toolID: "tc-3")
        )
        XCTAssertEqual(appState.floatingLiveCard.active?.card.status?.state, "Done",
                       "foreign session sharing a live name must never overwrite another chat's floated card")
        XCTAssertFalse(appState.floatingLiveCard.active?.sessionIDs.contains("chat-foreign") == true)
    }

    @MainActor
    func testKeptDashboardFloatingLiveCardReceivesUpdatesAndClearsOnDrop() throws {
        var mac = SavedDashboard(
            id: UUID(),
            label: "Mac",
            normalizedURL: "https://mac-\(UUID().uuidString.lowercased()).invalid"
        )
        mac.combined = true
        var vps = SavedDashboard(
            id: UUID(),
            label: "VPS",
            normalizedURL: "https://vps-\(UUID().uuidString.lowercased()).invalid"
        )
        vps.combined = true
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let appState = AppState(dashboardRegistry: registry)
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }

        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "t")
        let client = HermesClient(connection: connection, profile: "default", keepaliveInterval: nil, monitorsPath: false)
        let held = HeldDashboardRequests(baseURL: vps.normalizedURL, dashboardID: vps.id)
        addTeardownBlock { @MainActor in held.releaseAll() }
        let kept = KeptDashboardRuntime(client: client, bridge: held.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[vps.id] = kept

        let initial = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Remote Build",
            "live": "remote-build",
            "status": ["state": "Queued", "phase": "waiting"],
        ]]).first)
        appState.floatingLiveCard.float(
            initial,
            dashboardID: vps.id,
            profile: "default",
            workspaceProfile: "default",
            sessionID: "vps-chat-1",
            sessionIDs: ["vps-chat-1"]
        )
        XCTAssertEqual(appState.floatingLiveCardDashboardID, vps.id)

        // Even with no far chat open and no followed background chats on vps,
        // handleKeptDashboardEvent admits .toolComplete because vps owns the floated card.
        let runningOutput = #"{"ok":true,"cards":[{"type":"status","title":"Remote Build","live":"remote-build","status":{"state":"Compiling","phase":"active"}}]}"#
        appState.handleKeptDashboardEvent(
            .toolComplete(sessionId: "vps-chat-1", toolName: "conduit_show", toolOutput: runningOutput, toolID: "tc-vps"),
            from: vps.id,
            client: client
        )
        XCTAssertEqual(appState.floatingLiveCard.active?.card.status?.state, "Compiling")

        // Dropping the kept dashboard runtime clears its floated card.
        appState.dropKeptDashboardRuntime(vps.id)
        XCTAssertNil(appState.floatingLiveCard.active)
        XCTAssertFalse(appState.isFloatingLiveCardActive)
    }

    @MainActor
    func testOpenFloatingLiveCardChatPrefersListedSessionAndRespectsWorkspaceProfile() async throws {
        let appState = AppState()
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }
        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Bot Monitor",
            "live": "bot-monitor",
            "status": ["state": "Running", "phase": "active"],
        ]]).first)

        // Seed a durable row in `sessions`; floating state holds stale runtime ID first.
        var row = SessionSummary(
            id: "durable-a",
            alternateIds: ["runtime-a"],
            title: "Bot Monitor",
            model: "Hermes",
            updatedLabel: "now",
            profile: "bot-store",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
        row.storedSessionId = "durable-a"
        appState.sessions = [row]

        // 1) Bot Chat split: store profile ("bot-store") differs from workspace profile
        //    (matching activeProfile), and candidate selection prefers the listed durable ID.
        appState.floatingLiveCard.float(
            card,
            dashboardID: appState.activeDashboardID,
            profile: "bot-store",
            workspaceProfile: appState.activeProfile,
            sessionID: "runtime-a",
            sessionIDs: ["runtime-a", "durable-a"]
        )
        let botState = try XCTUnwrap(appState.floatingLiveCard.active)
        let resolvedBotTarget = await appState.resolveFloatingLiveCardJumpTarget(botState)
        XCTAssertEqual(resolvedBotTarget, "durable-a")

        // 2) If switching to workspaceProfile fails (offline / disconnected), jump-back aborts.
        appState.floatingLiveCard.float(
            card,
            dashboardID: appState.activeDashboardID,
            profile: "work",
            workspaceProfile: "work",
            sessionID: "runtime-a",
            sessionIDs: ["runtime-a", "durable-a"]
        )
        let otherProfileState = try XCTUnwrap(appState.floatingLiveCard.active)
        let abortedTarget = await appState.resolveFloatingLiveCardJumpTarget(otherProfileState)
        XCTAssertNil(abortedTarget, "jump-back must abort when switchProfile does not land on workspaceProfile")
    }

    @MainActor
    func testPerformSignInRequiredClearsActiveDashboardFloatingCard() throws {
        let mac = SavedDashboard(
            id: UUID(),
            label: "Mac",
            normalizedURL: "https://mac-\(UUID().uuidString.lowercased()).invalid"
        )
        let vps = SavedDashboard(
            id: UUID(),
            label: "VPS",
            normalizedURL: "https://vps-\(UUID().uuidString.lowercased()).invalid"
        )
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let appState = AppState(dashboardRegistry: registry)
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }

        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Build",
            "live": "build",
            "status": ["state": "Running", "phase": "active"],
        ]]).first)

        // Active dashboard's floated card is cleared on forced sign-in.
        appState.floatingLiveCard.float(
            card,
            dashboardID: mac.id,
            profile: "default",
            sessionID: "mac-chat-1",
            sessionIDs: ["mac-chat-1"]
        )
        XCTAssertTrue(appState.isFloatingLiveCardActive)
        appState.performSignInRequired(pendingFailure: .signInExpired, keepingNativeGrant: true)
        XCTAssertNil(appState.floatingLiveCard.active)
        XCTAssertFalse(appState.isFloatingLiveCardActive)

        // Another dashboard's floated card survives active dashboard sign-in expiry.
        appState.floatingLiveCard.float(
            card,
            dashboardID: vps.id,
            profile: "default",
            sessionID: "vps-chat-1",
            sessionIDs: ["vps-chat-1"]
        )
        appState.performSignInRequired(pendingFailure: .signInExpired, keepingNativeGrant: true)
        XCTAssertEqual(appState.floatingLiveCard.active?.dashboardID, vps.id)
    }

    @MainActor
    func testFloatingPiPCardHoldsKeptDashboardThroughBackgroundGraceAndReleasesOnStop() throws {
        var mac = SavedDashboard(
            id: UUID(),
            label: "Mac",
            normalizedURL: "https://mac-\(UUID().uuidString.lowercased()).invalid"
        )
        mac.combined = true
        var vps = SavedDashboard(
            id: UUID(),
            label: "VPS",
            normalizedURL: "https://vps-\(UUID().uuidString.lowercased()).invalid"
        )
        vps.combined = true
        let registry = SavedDashboardRegistry(activeDashboardID: mac.id, dashboards: [mac, vps])
        let appState = AppState(dashboardRegistry: registry)
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }

        let connection = HermesConnection(baseUrl: vps.normalizedURL, ticket: "t")
        let client = HermesClient(connection: connection, profile: "default", keepaliveInterval: nil, monitorsPath: false)
        let held = HeldDashboardRequests(baseURL: vps.normalizedURL, dashboardID: vps.id)
        addTeardownBlock { @MainActor in held.releaseAll() }
        let kept = KeptDashboardRuntime(client: client, bridge: held.bridge, connection: connection, keptAt: Date())
        appState.keptDashboardRuntimes[vps.id] = kept

        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Remote Build",
            "live": "remote-build",
            "status": ["state": "Running", "phase": "active"],
        ]]).first)
        appState.floatingLiveCard.float(
            card,
            dashboardID: vps.id,
            profile: "default",
            sessionID: "vps-chat-1",
            sessionIDs: ["vps-chat-1"]
        )

        // While floating only in-app (PiP not active), background grace does not hold vps.
        XCTAssertFalse(appState.floatingPiPCardHolds(dashboard: vps.id))

        // While system PiP is active for vps's card, background grace keeps vps's runtime alive.
        appState.isFloatingLiveCardPiPActive = true
        XCTAssertTrue(appState.floatingPiPCardHolds(dashboard: vps.id))
        XCTAssertFalse(appState.floatingPiPCardHolds(dashboard: mac.id))
        appState.dropUnheldKeptDashboardRuntimesForBackground()
        XCTAssertNotNil(appState.keptDashboardRuntimes[vps.id],
                        "active system PiP card must keep its kept dashboard runtime through background grace")
        XCTAssertTrue(appState.isFloatingLiveCardActive)

        // Once PiP stops, background grace releases the kept runtime normally.
        appState.isFloatingLiveCardPiPActive = false
        XCTAssertFalse(appState.floatingPiPCardHolds(dashboard: vps.id))
        appState.dropUnheldKeptDashboardRuntimesForBackground()
        XCTAssertNil(appState.keptDashboardRuntimes[vps.id])
        XCTAssertFalse(appState.isFloatingLiveCardActive)
    }

    @MainActor
    func testPiPImagePrefetchTargetsMatchAudioAndTileSizes() throws {
        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "media",
            "title": "Media Mix",
            "source": ["name": "Example"],
            "live": "media-mix",
            "media": [
                ["kind": "image", "url": "https://example.com/photo.png"],
                ["kind": "image", "url": "MEDIA:/home/u/.hermes/screenshots/frame.png", "mtime": 42],
                ["kind": "video", "url": "https://example.com/clip.mp4", "artwork": "https://example.com/poster.jpg"],
                ["kind": "audio", "url": "https://example.com/track.mp3", "artwork": "https://example.com/cover.jpg"],
            ],
        ]]).first)

        let targets = FloatingLiveCardController.pipImagePrefetchTargets(for: card)
        XCTAssertEqual(targets.count, 4)
        XCTAssertEqual(targets[0].source, .remote(try XCTUnwrap(URL(string: "https://example.com/photo.png"))))
        XCTAssertEqual(targets[0].maxPixelSize, BoundedRemoteImage.replyMaxPixelSize)
        XCTAssertEqual(targets[1].source, .gateway(path: "/home/u/.hermes/screenshots/frame.png", mtime: 42))
        XCTAssertEqual(targets[1].maxPixelSize, BoundedRemoteImage.replyMaxPixelSize)
        XCTAssertEqual(targets[2].source, .remote(try XCTUnwrap(URL(string: "https://example.com/poster.jpg"))))
        XCTAssertEqual(targets[2].maxPixelSize, BoundedRemoteImage.replyMaxPixelSize)
        XCTAssertEqual(targets[3].source, .remote(try XCTUnwrap(URL(string: "https://example.com/cover.jpg"))))
        XCTAssertEqual(targets[3].maxPixelSize, 512)
    }

    @MainActor
    func testBiometricProtectedDashboardBlocksSystemPiPAndTearsDownOnBackground() throws {
        let locked = SavedDashboard(
            id: UUID(),
            label: "Private",
            normalizedURL: "https://private-\(UUID().uuidString.lowercased()).invalid"
        )
        let registry = SavedDashboardRegistry(activeDashboardID: locked.id, dashboards: [locked])
        let appState = AppState(dashboardRegistry: registry)
        appState.faceIDUnlockedDashboards[locked.id] = SHA256.hash(data: Data("unlocked".utf8))
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }

        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Secret Job",
            "live": "secret-job",
            "status": ["state": "Running", "phase": "active"],
        ]]).first)

        appState.floatingLiveCard.float(
            card,
            dashboardID: locked.id,
            profile: "default",
            sessionID: "chat-secret",
            sessionIDs: ["chat-secret"]
        )
        XCTAssertTrue(appState.floatingCardDashboardRequiresBiometricLock)
        XCTAssertFalse(appState.floatingLiveCard.canUseSystemPiP)
        XCTAssertFalse(appState.floatingLiveCard.isPiPPossible)

        // Explicit startPiP and scene deactivation must not activate PiP for a protected dashboard.
        appState.floatingLiveCard.startPiP()
        appState.floatingLiveCard.noteSceneActive(false)
        XCTAssertFalse(appState.floatingLiveCard.isPiPActive)
        XCTAssertFalse(appState.floatingLiveCard.isPiPPossible)
    }

    @MainActor
    func testReboundRuntimeAliasCannotHijackFloatingCardOrShowAsFloating() throws {
        let appState = AppState()
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }
        let profile = appState.activeProfile

        // Chat A initially owns runtime "rt-1" with durable ID "dur-a".
        _ = appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "rt-1", durableID: "dur-a", profile: profile, source: .resume
        )
        let initial = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Deploy A",
            "live": "deploy",
            "status": ["state": "Building A", "phase": "active"],
        ]]).first)
        appState.floatingLiveCard.float(
            initial,
            dashboardID: appState.activeDashboardID,
            profile: profile,
            sessionID: "rt-1",
            sessionIDs: ["rt-1"],
            durableSessionID: "dur-a"
        )
        XCTAssertEqual(appState.floatingLiveCard.active?.durableSessionID, "dur-a")
        XCTAssertTrue(appState.floatingLiveCard.isFloating(
            liveName: "deploy",
            dashboardID: appState.activeDashboardID,
            sessionIDs: ["rt-1"]
        ))

        // Hermes authoritatively rebinds runtime "rt-1" to a different chat ("dur-b").
        _ = appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "rt-1", durableID: "dur-b", profile: profile, source: .resume
        )

        // Chat B's card on "rt-1" must NOT report as floating, and its conduit_show must NOT overwrite Chat A's card.
        XCTAssertFalse(appState.floatingLiveCard.isFloating(
            liveName: "deploy",
            dashboardID: appState.activeDashboardID,
            sessionIDs: ["rt-1", "dur-b"]
        ))
        let hijackedOutput = #"{"ok":true,"cards":[{"type":"status","title":"Deploy B","live":"deploy","status":{"state":"Hijacked","phase":"problem"}}]}"#
        appState.handleStreamEvent(
            .toolComplete(sessionId: "rt-1", toolName: "conduit_show", toolOutput: hijackedOutput, toolID: "tc-rebound")
        )
        XCTAssertEqual(appState.floatingLiveCard.active?.card.status?.state, "Building A",
                       "rebound runtime alias must never hijack the original chat's floated card")
        XCTAssertFalse(appState.floatingLiveCard.active?.sessionIDs.contains("dur-b") == true)

        // Chat A's own new runtime "rt-2" bound to "dur-a" still updates the card and prunes stale "rt-1".
        _ = appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "rt-2", durableID: "dur-a", profile: profile, source: .resume
        )
        let realUpdate = #"{"ok":true,"cards":[{"type":"status","title":"Deploy A","live":"deploy","status":{"state":"Shipped A","phase":"done"}}]}"#
        appState.handleStreamEvent(
            .toolComplete(sessionId: "rt-2", toolName: "conduit_show", toolOutput: realUpdate, toolID: "tc-real")
        )
        XCTAssertEqual(appState.floatingLiveCard.active?.card.status?.state, "Shipped A")
        XCTAssertFalse(appState.floatingLiveCard.active?.sessionIDs.contains("rt-1") == true,
                       "stale rebound runtime ID should be pruned on the next real update")
    }
}
