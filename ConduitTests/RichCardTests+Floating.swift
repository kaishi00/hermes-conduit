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
import SwiftUI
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

    @MainActor
    func testLiveCardFrameScrubberResolvesLiveAnchoredAndEvictedFrames() throws {
        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "media",
            "title": "Agent Screen",
            "live": "agent-screen",
            "source": ["name": "Browser"],
            "media": [["kind": "image", "url": "MEDIA:/opt/data/cache/conduit-live-frames/abc/f_0003.png", "mtime": 3000]],
            "frames": [
                ["url": "MEDIA:/opt/data/cache/conduit-live-frames/abc/f_0001.png", "mtime": 1000, "label": "Step 1", "at": 100],
                ["url": "MEDIA:/opt/data/cache/conduit-live-frames/abc/f_0002.png", "mtime": 2000, "label": "Step 2", "at": 110],
                ["url": "MEDIA:/opt/data/cache/conduit-live-frames/abc/f_0003.png", "mtime": 3000, "label": "Step 3", "at": 120],
            ],
        ]]).first)
        XCTAssertEqual(card.frames.count, 3)
        XCTAssertEqual(card.frames.map(\.label), ["Step 1", "Step 2", "Step 3"])

        // nil stays pinned to the latest frame.
        XCTAssertEqual(RichCardFrameScrubber.resolvedIndex(for: nil, in: card.frames), 2)
        // Scrubbing back anchors to that exact frame ID even when a newer frame arrives.
        let frame2ID = card.frames[1].id
        XCTAssertEqual(RichCardFrameScrubber.resolvedIndex(for: frame2ID, in: card.frames), 1)
        let frame4 = try XCTUnwrap(RichCardFrame(json: [
            "url": "MEDIA:/opt/data/cache/conduit-live-frames/abc/f_0004.png",
            "mtime": 4000,
            "label": "Step 4",
        ]))
        let expanded = card.frames + [frame4]
        XCTAssertEqual(RichCardFrameScrubber.resolvedIndex(for: frame2ID, in: expanded), 1)
        // If the anchored frame is evicted from the ring, fall back to the latest frame.
        let evicted = Array(expanded.dropFirst(2))
        XCTAssertEqual(RichCardFrameScrubber.resolvedIndex(for: frame2ID, in: evicted), evicted.count - 1)
    }

    @MainActor
    func testWatchFarCallEndedPreservesKeptDashboardHeldByActivePiPCard() throws {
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
        appState.keptDashboardRuntimes[vps.id] = KeptDashboardRuntime(
            client: client, bridge: held.bridge, connection: connection, keptAt: Date()
        )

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
        appState.isSceneActive = false
        appState.keptDashboardRuntimesGraceTask = nil
        appState.isFloatingLiveCardPiPActive = true

        // Ending a Watch call on vps while vps's PiP card is active must NOT drop vps.
        appState.watchFarCallEnded(vps.id)
        XCTAssertNotNil(appState.keptDashboardRuntimes[vps.id])
        XCTAssertTrue(appState.isFloatingLiveCardActive)

        // Once PiP stops, watchFarCallEnded releases vps normally.
        appState.isFloatingLiveCardPiPActive = false
        appState.watchFarCallEnded(vps.id)
        XCTAssertNil(appState.keptDashboardRuntimes[vps.id])
    }

    @MainActor
    func testFloatedOrdinaryChatContinuesUpdatingAfterWorkspaceProfileSwitch() throws {
        let appState = AppState()
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }
        let initial = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Work Build",
            "live": "work-build",
            "status": ["state": "Step 1", "phase": "active"],
        ]]).first)
        appState.floatingLiveCard.float(
            initial,
            dashboardID: appState.activeDashboardID,
            profile: "work",
            workspaceProfile: "work",
            sessionID: "chat-work-1",
            sessionIDs: ["chat-work-1"],
            durableSessionID: "chat-work-1"
        )
        // User switches workspace to "personal" while "work" chat keeps streaming.
        appState.activeProfile = "personal"
        let update = #"{"ok":true,"cards":[{"type":"status","title":"Work Build","live":"work-build","status":{"state":"Step 2","phase":"done"}}]}"#
        appState.handleStreamEvent(
            .toolComplete(sessionId: "chat-work-1", toolName: "conduit_show", toolOutput: update, toolID: "tc-prof")
        )
        XCTAssertEqual(appState.floatingLiveCard.active?.card.status?.state, "Step 2",
                       "floated ordinary chat must keep updating after switching workspace profiles")
    }

    @MainActor
    func testReboundAliasRejectedEvenWhenSourceChatHadNoDurableIDAtFloatTime() throws {
        let appState = AppState()
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }
        let profile = appState.activeProfile

        // Existing catalog chat B ("dur-b") is already listed in sessions.
        var rowB = SessionSummary(
            id: "dur-b",
            alternateIds: [],
            title: "Other Chat",
            model: "Hermes",
            updatedLabel: "now",
            profile: profile,
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
        rowB.storedSessionId = "dur-b"
        appState.sessions = [rowB]

        // Brand-new chat A floats mid-first-turn with no durable ID yet ("rt-new").
        let initial = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Fresh Deploy",
            "live": "deploy",
            "status": ["state": "Starting", "phase": "active"],
        ]]).first)
        appState.floatingLiveCard.float(
            initial,
            dashboardID: appState.activeDashboardID,
            profile: profile,
            sessionID: "rt-new",
            sessionIDs: ["rt-new"],
            durableSessionID: nil
        )
        XCTAssertNil(appState.floatingLiveCard.active?.durableSessionID)

        // Hermes authoritatively rebinds "rt-new" to existing catalog chat "dur-b".
        _ = appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "rt-new", durableID: "dur-b", profile: profile, source: .resume
        )
        let hijacked = #"{"ok":true,"cards":[{"type":"status","title":"Other Deploy","live":"deploy","status":{"state":"Hijacked","phase":"problem"}}]}"#
        appState.handleStreamEvent(
            .toolComplete(sessionId: "rt-new", toolName: "conduit_show", toolOutput: hijacked, toolID: "tc-nodur")
        )
        XCTAssertEqual(appState.floatingLiveCard.active?.card.status?.state, "Starting",
                       "rebound runtime alias owned by a different catalog chat must not hijack an unbound float")
    }

    @MainActor
    func testJumpBackPrefersDurableIDOverReboundRuntimeAlias() async throws {
        let appState = AppState()
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }
        let profile = appState.activeProfile

        // Both chat A ("dur-a") and chat B ("rt-rebound" after rebind) are listed in sessions.
        var rowA = SessionSummary(
            id: "dur-a",
            alternateIds: [],
            title: "Chat A",
            model: "Hermes",
            updatedLabel: "now",
            profile: profile,
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
        rowA.storedSessionId = "dur-a"
        var rowB = SessionSummary(
            id: "rt-rebound",
            alternateIds: [],
            title: "Chat B",
            model: "Hermes",
            updatedLabel: "now",
            profile: profile,
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: nil
        )
        rowB.storedSessionId = "dur-b"
        appState.sessions = [rowB, rowA]

        _ = appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "rt-rebound", durableID: "dur-b", profile: profile, source: .resume
        )
        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Deploy",
            "live": "deploy",
            "status": ["state": "Done", "phase": "done"],
        ]]).first)
        appState.floatingLiveCard.float(
            card,
            dashboardID: appState.activeDashboardID,
            profile: profile,
            workspaceProfile: profile,
            sessionID: "rt-rebound",
            sessionIDs: ["rt-rebound", "dur-a"],
            durableSessionID: "dur-a"
        )
        let state = try XCTUnwrap(appState.floatingLiveCard.active)
        let target = await appState.resolveFloatingLiveCardJumpTarget(state)
        XCTAssertEqual(target, "dur-a", "jump-back must prefer durableSessionID over a rebound runtime alias")
    }

    @MainActor
    func testIsFloatingScopesByStoreProfile() throws {
        let controller = FloatingLiveCardController()
        addTeardownBlock { @MainActor in controller.dismiss() }
        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Build",
            "live": "build",
            "status": ["state": "Running", "phase": "active"],
        ]]).first)
        let dash = UUID()
        controller.float(card, dashboardID: dash, profile: "work", sessionID: "shared-id", sessionIDs: ["shared-id"])
        XCTAssertTrue(controller.isFloating(liveName: "build", dashboardID: dash, profile: "work", sessionIDs: ["shared-id"]))
        XCTAssertFalse(controller.isFloating(liveName: "build", dashboardID: dash, profile: "personal", sessionIDs: ["shared-id"]))
    }

    @MainActor
    func testRichChecklistBridgeServesKeptDashboardOwningFloatedCard() throws {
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
        appState.keptDashboardRuntimes[vps.id] = KeptDashboardRuntime(
            client: client, bridge: held.bridge, connection: connection, keptAt: Date()
        )

        // Without a floated card on vps, richChecklistBridge rejects vps while mac is on screen.
        XCTAssertThrowsError(try appState.richChecklistBridge(for: vps.id))

        // With a floated checklist card from vps, richChecklistBridge serves vps's kept bridge.
        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "checklist",
            "title": "Release Checklist",
            "live": "release-checklist",
            "checklist": [["text": "Run tests", "done": false]],
        ]]).first)
        appState.floatingLiveCard.float(
            card,
            dashboardID: vps.id,
            profile: "default",
            sessionID: "vps-rt-1",
            sessionIDs: ["vps-rt-1", "vps-dur-1"],
            durableSessionID: "vps-dur-1"
        )
        // Generic board taps (no floatingChecklist scope) and other chats on vps are still refused off-screen.
        XCTAssertThrowsError(try appState.richChecklistBridge(for: vps.id))
        XCTAssertThrowsError(try appState.richChecklistBridge(
            for: vps.id,
            floatingChecklist: (profile: "default", sessionIDs: ["other-vps-chat"])
        ))
        // If vps rebinds "vps-rt-1" to a different durable chat, a checklist carrying only [vps-rt-1, vps-dur-other] is refused.
        _ = appState.keptDashboardRuntimes[vps.id]?.runtime.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "vps-rt-1", durableID: "vps-dur-other", profile: "default", source: .resume
        )
        XCTAssertThrowsError(try appState.richChecklistBridge(
            for: vps.id,
            floatingChecklist: (profile: "default", sessionIDs: ["vps-rt-1", "vps-dur-other"])
        ))
        // The active floating checklist's own durable ID still receives vps's kept bridge.
        let bridge = try appState.richChecklistBridge(
            for: vps.id,
            floatingChecklist: (profile: "default", sessionIDs: ["vps-rt-1", "vps-dur-1"])
        )
        XCTAssertTrue(bridge === held.bridge)
    }

    @MainActor
    func testAnswerlessConduitShowArgumentsStripModelSuppliedFrames() throws {
        let input = #"{"cards":[{"type":"media","title":"Screen","source":{"name":"Host"},"live":"agent-screen","media":[{"kind":"image","url":"MEDIA:/tmp/b.png","mtime":200}],"frames":[{"url":"MEDIA:/tmp/a.png","mtime":100},{"url":"MEDIA:/tmp/b.png","mtime":200}]}]}"#
        let tool = ToolActivity(id: "tc-no-answer", name: RichCard.toolName, input: input, output: nil, status: .complete)
        let cards = RichCard.cards(for: tool)
        XCTAssertEqual(cards.count, 1)
        XCTAssertTrue(cards[0].frames.isEmpty, "answerless tool arguments must not promote model-supplied frames to host history")
    }

    @MainActor
    func testDuplicateLiveAndLiveModelBoundaryStripFrames() throws {
        let schema = try XCTUnwrap(RichCardSchema.bundled)
        let frame1: [String: Any] = ["url": "MEDIA:/tmp/a.png", "mtime": 100]
        let frame2: [String: Any] = ["url": "MEDIA:/tmp/b.png", "mtime": 200]
        let rawCards: [[String: Any]] = [
            [
                "type": "media",
                "title": "First",
                "source": ["name": "Host"],
                "live": "agent-screen",
                "media": [["kind": "image", "url": "MEDIA:/tmp/b.png", "mtime": 200]],
                "frames": [frame1, frame2],
            ],
            [
                "type": "media",
                "title": "Duplicate",
                "source": ["name": "Host"],
                "live": "agent-screen",
                "media": [["kind": "image", "url": "MEDIA:/tmp/c.png", "mtime": 300]],
                "frames": [frame1, ["url": "MEDIA:/tmp/c.png", "mtime": 300]],
            ],
            [
                "type": "composed",
                "title": "First composed",
                "live": "composed-screen",
                "sections": [["items": [["kind": "image", "url": "MEDIA:/tmp/b.png", "mtime": 200]]]],
                "frames": [frame1, frame2],
            ],
            [
                "type": "composed",
                "title": "Duplicate composed",
                "live": "composed-screen",
                "sections": [["items": [["kind": "image", "url": "MEDIA:/tmp/c.png", "mtime": 300]]]],
                "frames": [frame1, ["url": "MEDIA:/tmp/c.png", "mtime": 300]],
            ],
        ]

        // Duplicate live strips both `live` and `frames` from demoted cards while keeping first cards intact.
        let normalized = schema.normalizeCards(rawCards)
        XCTAssertEqual(normalized.count, 4)
        XCTAssertEqual(normalized[0]["live"] as? String, "agent-screen")
        XCTAssertEqual((normalized[0]["frames"] as? [[String: Any]])?.count, 2)
        XCTAssertNil(normalized[1]["live"])
        XCTAssertNil(normalized[1]["frames"])
        XCTAssertEqual(normalized[2]["live"] as? String, "composed-screen")
        XCTAssertEqual((normalized[2]["frames"] as? [[String: Any]])?.count, 2)
        XCTAssertNil(normalized[3]["live"])
        XCTAssertNil(normalized[3]["frames"])

        // Live-model `show_on_screen` input boundary (`allowFrames: false`) strips all model-supplied `frames`.
        let liveNormalized = schema.normalizeCards(rawCards, allowFrames: false)
        XCTAssertEqual(liveNormalized.count, 4)
        for card in liveNormalized {
            XCTAssertNil(card["frames"])
        }
    }

    @MainActor
    func testWatchFarCallEndedInsideFarScopePreservesActivePiPCard() throws {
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
            "title": "VPS Build",
            "live": "vps-build",
            "status": ["state": "Running", "phase": "active"],
        ]]).first)
        appState.floatingLiveCard.float(card, dashboardID: vps.id, profile: "default", sessionID: "vps-1", sessionIDs: ["vps-1"])
        appState.isFloatingLiveCardPiPActive = true
        appState.isSceneActive = false
        appState.keptDashboardRuntimesGraceTask = nil

        // Simulate WatchDirectBroker calling watchFarCallEnded from inside the far dashboard's runtime scope.
        appState.act(onRuntime: kept.runtime) {
            appState.watchFarCallEnded(vps.id)
        }
        XCTAssertNotNil(appState.keptDashboardRuntimes[vps.id], "watchFarCallEnded in far scope must keep runtime held by active PiP card")
        XCTAssertNotNil(appState.floatingLiveCard.active)
    }

    @MainActor
    func testUnboundFloatAfterProfileSwitchRejectsUnconfirmedRuntimeAlias() throws {
        let appState = AppState()
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }
        appState.activeProfile = "work"

        let initial = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Build",
            "live": "build",
            "status": ["state": "Step 1", "phase": "active"],
        ]]).first)
        // Float unbound (durableSessionID: nil) under "work" with runtime ID "rt-shared".
        appState.floatingLiveCard.float(
            initial,
            dashboardID: appState.activeDashboardID,
            profile: "work",
            workspaceProfile: "work",
            sessionID: "rt-shared",
            sessionIDs: ["rt-shared"],
            durableSessionID: nil
        )
        // Switch workspace profile to "personal" with no catalog or identity evidence for "rt-shared" in "work".
        appState.activeProfile = "personal"
        appState.sessions = []

        let hijackOutput = #"{"ok":true,"cards":[{"type":"status","title":"Build","live":"build","status":{"state":"Hijacked","phase":"done"}}]}"#
        appState.observeFloatingLiveCardStreamEvent(
            .toolComplete(sessionId: "rt-shared", toolName: RichCard.toolName, toolOutput: hijackOutput, toolID: "t-hijack")
        )
        XCTAssertEqual(appState.floatingLiveCard.active?.card.status?.state, "Step 1",
                       "unbound float must not adopt unconfirmed post-switch runtime alias")
    }

    @MainActor
    func testScrubberAnchorDisambiguatesDuplicatesAndClearsStaleCaption() throws {
        let dup1 = try XCTUnwrap(RichCardFrame(json: ["url": "MEDIA:/tmp/a.png", "mtime": 100]))
        let dup2 = try XCTUnwrap(RichCardFrame(json: ["url": "MEDIA:/tmp/a.png", "mtime": 100]))
        let latest = try XCTUnwrap(RichCardFrame(json: ["url": "MEDIA:/tmp/b.png", "mtime": 200, "label": "Latest"]))
        let frames = [dup1, dup2, latest]
        let anchors = RichCardFrameScrubber.anchorIDs(for: frames)
        XCTAssertEqual(Set(anchors).count, 3)
        XCTAssertEqual(RichCardFrameScrubber.resolvedIndex(for: anchors[0], in: frames), 0)
        XCTAssertEqual(RichCardFrameScrubber.resolvedIndex(for: anchors[1], in: frames), 1)

        let media = RichMedia(
            kind: .image, url: nil, gatewayPath: "/tmp/b.png", mtime: 200,
            title: "Screen", by: nil, caption: "Newest caption",
            duration: nil, artwork: nil, page: nil
        )
        let scrubbed = media.replacingImageSource(dup1.source, caption: dup1.label)
        XCTAssertNil(scrubbed.caption, "historical frame with nil label must not keep newest frame's caption")
    }

    @MainActor
    func testScrubberAnchorSurvivesEvictionOfEarlierDuplicate() throws {
        let a1 = try XCTUnwrap(RichCardFrame(json: ["url": "MEDIA:/tmp/a.png", "mtime": 100]))
        let a2 = try XCTUnwrap(RichCardFrame(json: ["url": "MEDIA:/tmp/a.png", "mtime": 100]))
        let b = try XCTUnwrap(RichCardFrame(json: ["url": "MEDIA:/tmp/b.png", "mtime": 200]))
        let c = try XCTUnwrap(RichCardFrame(json: ["url": "MEDIA:/tmp/c.png", "mtime": 300]))
        let d = try XCTUnwrap(RichCardFrame(json: ["url": "MEDIA:/tmp/d.png", "mtime": 400]))

        let initial = [a1, a2, b, c]
        let anchors = RichCardFrameScrubber.anchorIDs(for: initial)
        XCTAssertEqual(Set(anchors).count, 4)
        let selectedSecondA = anchors[1]

        // Shift window left: drop a1 (earlier duplicate) and append d.
        let shifted = [a2, b, c, d]
        XCTAssertEqual(
            RichCardFrameScrubber.resolvedIndex(for: selectedSecondA, in: shifted),
            0,
            "retained duplicate must keep its anchor after an earlier duplicate is evicted"
        )
    }

    @MainActor
    func testPostSwitchConflictingActiveProfileOwnerBlocksFloatedUpdate() throws {
        let appState = AppState()
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }
        appState.activeProfile = "work"
        _ = appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "rt-shared", durableID: "dur-work", profile: "work", source: .resume
        )
        let initial = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Work Build",
            "live": "build",
            "status": ["state": "Work Step 1", "phase": "active"],
        ]]).first)
        appState.floatingLiveCard.float(
            initial,
            dashboardID: appState.activeDashboardID,
            profile: "work",
            workspaceProfile: "work",
            sessionID: "rt-shared",
            sessionIDs: ["rt-shared", "dur-work"],
            durableSessionID: "dur-work"
        )
        // Switch workspace to personal, where personal has reused "rt-shared" for "dur-personal".
        appState.activeProfile = "personal"
        _ = appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "rt-shared", durableID: "dur-personal", profile: "personal", source: .resume
        )

        let personalEvent = #"{"ok":true,"cards":[{"type":"status","title":"Personal Build","live":"build","status":{"state":"Personal Step 2","phase":"done"}}]}"#
        appState.observeFloatingLiveCardStreamEvent(
            .toolComplete(sessionId: "rt-shared", toolName: RichCard.toolName, toolOutput: personalEvent, toolID: "tc-conflict")
        )
        XCTAssertEqual(
            appState.floatingLiveCard.active?.card.status?.state,
            "Work Step 1",
            "conflicting activeProfile runtime owner must block cross-profile overwrite of floated card"
        )
    }

    @MainActor
    func testLiveComposedCardNormalizedJSONIgnoresFrameHistoryUpdates() throws {
        let baseCard: [String: Any] = [
            "type": "composed",
            "title": "Live Form",
            "live": "live-form",
            "sections": [[
                "items": [
                    ["kind": "image", "url": "MEDIA:/tmp/shot.png", "mtime": 100],
                    ["kind": "field", "id": "note", "label": "Note", "input": "text"],
                ]
            ]],
        ]
        var withFrames = baseCard
        withFrames["frames"] = [
            ["url": "MEDIA:/tmp/f1.png", "mtime": 50, "label": "Step 1"],
            ["url": "MEDIA:/tmp/f2.png", "mtime": 100, "label": "Step 2"],
        ]
        let card1 = try XCTUnwrap(RichCard.cards(raw: [baseCard]).first)
        let card2 = try XCTUnwrap(RichCard.cards(raw: [withFrames]).first)
        XCTAssertEqual(card1.normalizedJSON, card2.normalizedJSON,
                       "appending host-maintained frames must not invalidate composed card field/tap identity")
    }

    @MainActor
    func testUnboundFloatRejectsReboundAliasWithRealisticLiveCatalogRow() throws {
        let appState = AppState()
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }
        let profile = appState.activeProfile

        // Brand-new chat A floats mid-first-turn with no durable ID yet ("rt-new").
        let initial = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Fresh Deploy",
            "live": "deploy",
            "status": ["state": "Starting", "phase": "active"],
        ]]).first)
        appState.floatingLiveCard.float(
            initial,
            dashboardID: appState.activeDashboardID,
            profile: profile,
            sessionID: "rt-new",
            sessionIDs: ["rt-new"],
            durableSessionID: nil
        )

        // Hermes rebinds "rt-new" to chat B with the realistic live catalog shape:
        // `id == "rt-new"`, `storedSessionId == "dur-b"`, `alternateIds == ["dur-b"]`.
        var rowB = SessionSummary(
            id: "rt-new",
            alternateIds: ["dur-b"],
            title: "Other Chat B",
            model: "Hermes",
            updatedLabel: "now",
            profile: profile,
            source: .chat,
            isActive: true,
            isArchived: false,
            lineageRootId: nil
        )
        rowB.storedSessionId = "dur-b"
        appState.sessions = [rowB]
        _ = appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "rt-new", durableID: "dur-b", profile: profile, source: .resume
        )

        let hijack = #"{"ok":true,"cards":[{"type":"status","title":"Other Deploy","live":"deploy","status":{"state":"Hijacked by B","phase":"done"}}]}"#
        appState.observeFloatingLiveCardStreamEvent(
            .toolComplete(sessionId: "rt-new", toolName: RichCard.toolName, toolOutput: hijack, toolID: "tc-hijack-live-row")
        )
        XCTAssertEqual(appState.floatingLiveCard.active?.card.status?.state, "Starting",
                       "unbound float must reject rebound runtime alias even when chat B's live catalog row uses id == runtime")
        XCTAssertNil(appState.floatingLiveCard.active?.durableSessionID,
                     "rejected rebound alias must not bind durableSessionID to chat B")
    }

    /// Issue 5239: a card floated in a new chat's first turn has no durable
    /// id. Hermes naming that chat (its live registry, its chat list) is
    /// the card's own chat, not another's claim to its runtime id.
    @MainActor
    func testUnboundFloatTakesTheIDHermesFirstNamedItsChatBy() throws {
        for throughCatalog in [false, true] {
            let appState = AppState()
            addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }
            let profile = appState.activeProfile
            try floatFreshCard(in: appState, sessionID: "rt-new")

            var own = freshRow(id: "dur-own", profile: profile)
            own.storedSessionId = "dur-own"
            own.alternateIds = ["rt-new"]
            appState.sessions = [own]
            if throughCatalog {
                appState.conversationIdentityIndex.recordCatalogIdentity([own], profile: profile)
            } else {
                _ = appState.conversationIdentityIndex.recordAuthoritative(
                    runtimeID: "rt-new", durableID: "dur-own", profile: profile, source: .activeList
                )
            }

            observeFreshUpdate("Step 2", sessionID: "rt-new", in: appState)
            XCTAssertEqual(appState.floatingLiveCard.active?.card.status?.state, "Step 2")
            XCTAssertEqual(appState.floatingLiveCard.active?.durableSessionID, "dur-own")

            // Bound now, so another chat given its runtime id stays out.
            _ = appState.conversationIdentityIndex.recordAuthoritative(
                runtimeID: "rt-new", durableID: "dur-b", profile: profile, source: .resume
            )
            observeFreshUpdate("Hijacked", sessionID: "rt-new", in: appState)
            XCTAssertEqual(appState.floatingLiveCard.active?.card.status?.state, "Step 2")
        }
    }

    /// The runtime's first name stops counting once another chat has it.
    @MainActor
    func testARuntimesFirstNameGoesWhenAnotherChatClaimsIt() {
        let index = ConversationIdentityIndex()
        _ = index.recordAuthoritative(runtimeID: "rt-a", durableID: "dur-a", profile: "work", source: .activeList)
        XCTAssertEqual(index.firstNamedDurableID(forRuntime: "rt-a", profile: "work"), "dur-a")
        XCTAssertNil(index.firstNamedDurableID(forRuntime: "rt-a", profile: "home"))
        _ = index.recordAuthoritative(runtimeID: "rt-a", durableID: "dur-b", profile: "work", source: .activeList)
        XCTAssertNil(index.firstNamedDurableID(forRuntime: "rt-a", profile: "work"))

        // One first seen as the answer to opening a chat may be another's.
        _ = index.recordAuthoritative(runtimeID: "rt-c", durableID: "dur-c", profile: "work", source: .resume)
        XCTAssertNil(index.firstNamedDurableID(forRuntime: "rt-c", profile: "work"))

        _ = index.recordAuthoritative(runtimeID: "rt-d", durableID: "dur-d", profile: "work", source: .create)
        let copy = ConversationIdentityIndex()
        copy.replaceAll(with: index)
        XCTAssertEqual(copy.firstNamedDurableID(forRuntime: "rt-d", profile: "work"), "dur-d")
        copy.removeSessionIDs(["dur-d"], profile: "work")
        XCTAssertNil(copy.firstNamedDurableID(forRuntime: "rt-d", profile: "work"))
        index.removeAll()
        XCTAssertNil(index.firstNamedDurableID(forRuntime: "rt-d", profile: "work"))
    }

    /// Issue 5239: tapping a card floated without a durable id opens its own
    /// chat once Hermes has named it, and never the chat its runtime id
    /// went to since.
    @MainActor
    func testJumpBackFromAnUnboundFloatNeverOpensTheChatThatTookItsRuntime() async throws {
        let appState = AppState()
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }
        let profile = appState.activeProfile
        try floatFreshCard(in: appState, sessionID: "rt-new")
        let state = try XCTUnwrap(appState.floatingLiveCard.active)

        var target = await appState.resolveFloatingLiveCardJumpTarget(state)
        XCTAssertEqual(target, "rt-new", "nothing else has claimed it")

        _ = appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "rt-new", durableID: "dur-own", profile: profile, source: .activeList
        )
        target = await appState.resolveFloatingLiveCardJumpTarget(state)
        XCTAssertEqual(target, "dur-own")

        var other = freshRow(id: "rt-new", profile: profile)
        other.storedSessionId = "dur-b"
        appState.sessions = [other]
        _ = appState.conversationIdentityIndex.recordAuthoritative(
            runtimeID: "rt-new", durableID: "dur-b", profile: profile, source: .resume
        )
        target = await appState.resolveFloatingLiveCardJumpTarget(state)
        XCTAssertNil(target, "the runtime is another chat's now")
    }

    /// Issue 5241: an image that loads after a newer version of the card
    /// arrived is still drawn when that version shows it.
    @MainActor
    func testAPiPImageBelongsToAnyVersionOfTheCardThatShowsIt() throws {
        func card(_ title: String, image: String) throws -> RichCard {
            try XCTUnwrap(RichCard.cards(raw: [[
                "type": "media",
                "title": title,
                "source": ["name": "Example"],
                "live": "shot",
                "media": [["kind": "image", "url": image]],
            ]]).first)
        }
        let first = try card("Working", image: "https://example.com/a.png")
        let key = try XCTUnwrap(FloatingLiveCardController.pipImagePrefetchTargets(for: first).first).dedupeKey
        XCTAssertTrue(FloatingLiveCardController.pipCard(try card("Done", image: "https://example.com/a.png"), shows: key))
        XCTAssertFalse(FloatingLiveCardController.pipCard(try card("Done", image: "https://example.com/b.png"), shows: key))
    }

    @MainActor
    private func floatFreshCard(in appState: AppState, sessionID: String) throws {
        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Fresh Deploy",
            "live": "deploy",
            "status": ["state": "Starting", "phase": "active"],
        ]]).first)
        appState.floatingLiveCard.float(
            card,
            dashboardID: appState.activeDashboardID,
            profile: appState.activeProfile,
            workspaceProfile: appState.activeProfile,
            sessionID: sessionID,
            sessionIDs: [sessionID],
            durableSessionID: nil
        )
    }

    @MainActor
    private func observeFreshUpdate(_ words: String, sessionID: String, in appState: AppState) {
        let output = #"{"ok":true,"cards":[{"type":"status","title":"Fresh Deploy","live":"deploy","status":{"state":"\#(words)","phase":"active"}}]}"#
        appState.observeFloatingLiveCardStreamEvent(
            .toolComplete(sessionId: sessionID, toolName: RichCard.toolName, toolOutput: output, toolID: "t-\(words)")
        )
    }

    private func freshRow(id: String, profile: String) -> SessionSummary {
        SessionSummary(
            id: id,
            alternateIds: [],
            title: "Fresh Deploy",
            model: "Hermes",
            updatedLabel: "now",
            profile: profile,
            source: .chat,
            isActive: true,
            isArchived: false,
            lineageRootId: nil
        )
    }

    @MainActor
    func testBoundFloatPostSwitchUpdateIgnoresNilProfileRuntimeOnlyRow() throws {
        let appState = AppState()
        addTeardownBlock { @MainActor in appState.floatingLiveCard.dismiss() }
        appState.activeProfile = "work"
        let initial = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "status",
            "title": "Work Build",
            "live": "build",
            "status": ["state": "Step 1", "phase": "active"],
        ]]).first)
        appState.floatingLiveCard.float(
            initial,
            dashboardID: appState.activeDashboardID,
            profile: "work",
            workspaceProfile: "work",
            sessionID: "rt-work",
            sessionIDs: ["rt-work", "dur-work"],
            durableSessionID: "dur-work"
        )
        appState.activeProfile = "personal"
        // A nil-profile runtime-only catalog row for the floated chat's own runtime ID.
        appState.sessions = [
            SessionSummary(
                id: "rt-work",
                alternateIds: [],
                title: "Work Build",
                model: "Hermes",
                updatedLabel: "now",
                profile: nil,
                source: .chat,
                isActive: true,
                isArchived: false,
                lineageRootId: nil
            )
        ]

        let update = #"{"ok":true,"cards":[{"type":"status","title":"Work Build","live":"build","status":{"state":"Step 2","phase":"done"}}]}"#
        appState.observeFloatingLiveCardStreamEvent(
            .toolComplete(sessionId: "rt-work", toolName: RichCard.toolName, toolOutput: update, toolID: "tc-nil-prof")
        )
        XCTAssertEqual(appState.floatingLiveCard.active?.card.status?.state, "Step 2",
                       "nil-profile runtime-only row for the floated chat itself must not block post-switch updates")
    }

    @MainActor
    func testCaptureLiveFrameScrubberScreenshotsIfRequested() async throws {
        guard ProcessInfo.processInfo.environment["CAPTURE_LIVE_FRAMES_SHOTS"] == "1" else { return }
        let outDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LIVE_FRAMES_SHOTS_DIR"] ?? "/tmp")

        func makeBrowserFramePNG(step: Int, title: String, subtitle: String, accent: UIColor, badge: String) -> String {
            let size = CGSize(width: 720, height: 420)
            let renderer = UIGraphicsImageRenderer(size: size)
            let image = renderer.image { ctx in
                UIColor(red: 0.09, green: 0.11, blue: 0.15, alpha: 1).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                // Top browser chrome
                UIColor(red: 0.14, green: 0.16, blue: 0.22, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: 52))
                for (i, dotColor) in [UIColor.systemRed, UIColor.systemYellow, UIColor.systemGreen].enumerated() {
                    dotColor.setFill()
                    ctx.cgContext.fillEllipse(in: CGRect(x: 18 + CGFloat(i) * 20, y: 19, width: 12, height: 12))
                }
                let urlRect = CGRect(x: 92, y: 12, width: 520, height: 28)
                UIColor(white: 1, alpha: 0.08).setFill()
                UIBezierPath(roundedRect: urlRect, cornerRadius: 8).fill()
                ("https://shop.example.test/checkout/step-\(step)" as NSString).draw(
                    in: urlRect.insetBy(dx: 12, dy: 5),
                    withAttributes: [.font: UIFont.monospacedSystemFont(ofSize: 13, weight: .medium), .foregroundColor: UIColor.lightGray]
                )
                // Main card surface inside browser
                let panel = CGRect(x: 36, y: 84, width: size.width - 72, height: size.height - 120)
                UIColor(red: 0.13, green: 0.16, blue: 0.22, alpha: 1).setFill()
                UIBezierPath(roundedRect: panel, cornerRadius: 18).fill()
                accent.withAlphaComponent(0.22).setFill()
                let pill = CGRect(x: panel.minX + 24, y: panel.minY + 24, width: 140, height: 30)
                UIBezierPath(roundedRect: pill, cornerRadius: 15).fill()
                (badge as NSString).draw(
                    in: pill.insetBy(dx: 14, dy: 6),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 14, weight: .bold), .foregroundColor: accent]
                )
                (title as NSString).draw(
                    in: CGRect(x: panel.minX + 24, y: panel.minY + 72, width: panel.width - 48, height: 48),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 30, weight: .bold), .foregroundColor: UIColor.white]
                )
                (subtitle as NSString).draw(
                    in: CGRect(x: panel.minX + 24, y: panel.minY + 124, width: panel.width - 48, height: 60),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 18, weight: .regular), .foregroundColor: UIColor(white: 0.78, alpha: 1)]
                )
                // Progress bar
                let track = CGRect(x: panel.minX + 24, y: panel.maxY - 56, width: panel.width - 48, height: 14)
                UIColor(white: 1, alpha: 0.12).setFill()
                UIBezierPath(roundedRect: track, cornerRadius: 7).fill()
                let fill = CGRect(x: track.minX, y: track.minY, width: track.width * CGFloat(step) / 4.0, height: track.height)
                accent.setFill()
                UIBezierPath(roundedRect: fill, cornerRadius: 7).fill()
            }
            let data = image.pngData() ?? Data()
            return "data:image/png;base64," + data.base64EncodedString()
        }

        let framesSpec: [(String, Int64, String, String, String, UIColor, String)] = [
            ("/opt/data/cache/conduit-live-frames/demo/f_0001.png", 1000, "Opened storefront", "Storefront loaded", "Browsing catalog for requested item", .systemBlue, "STEP 1 / 4"),
            ("/opt/data/cache/conduit-live-frames/demo/f_0002.png", 2000, "Filled shipping form", "Shipping address filled", "Entering delivery details and verifying zip code", .systemOrange, "STEP 2 / 4"),
            ("/opt/data/cache/conduit-live-frames/demo/f_0003.png", 3000, "Reviewed cart total", "Cart total verified", "Confirming subtotal ($48.00) before checkout", .systemPurple, "STEP 3 / 4"),
            ("/opt/data/cache/conduit-live-frames/demo/f_0004.png", 4000, "Order confirmed", "Order #4821 confirmed", "Confirmation receipt saved to workspace", .systemGreen, "LIVE · DONE"),
        ]
        var dataURLs: [String: String] = [:]
        for spec in framesSpec {
            dataURLs[spec.0] = makeBrowserFramePNG(step: Int(spec.1 / 1000), title: spec.3, subtitle: spec.4, accent: spec.5, badge: spec.6)
        }
        let appState = AppState()
        let resolver = GatewayMediaDataURLResolver(appState: appState, profile: "default")
        // Pre-populate TranscriptPictureMemory so synchronous snapshot & first frame draw crisp images.
        for spec in framesSpec {
            if let dataURL = dataURLs[spec.0],
               let raw = DataURLLimits.decodeBase64DataURL(dataURL, prefix: "data:image/"),
               case .image(let img) = BoundedRemoteImage.decode(raw, maxPixelSize: 2048),
               let key = resolver.imageCacheKey(forCardMediaPath: spec.0, mtime: spec.1) {
                TranscriptPictureMemory.remember(img, for: key)
            }
        }

        let card = try XCTUnwrap(RichCard.cards(raw: [[
            "type": "media",
            "title": "Browser Agent",
            "live": "browser-agent",
            "source": ["name": "Playwright"],
            "media": [[
                "kind": "image",
                "url": "MEDIA:\(framesSpec[3].0)",
                "mtime": framesSpec[3].1,
                "caption": "Order confirmed — #4821",
            ]],
            "frames": framesSpec.map { spec in
                [
                    "url": "MEDIA:\(spec.0)",
                    "mtime": spec.1,
                    "label": spec.2,
                    "at": 1734365000 + Int(spec.1 / 100),
                ] as [String: Any]
            },
        ]]).first)

        // Screenshot 1: Inline live card with frame scrubber scrubbed to Frame 2/4 ("Filled shipping form") + Live jump pill.
        struct ScrubbedInlinePreview: View {
            let card: RichCard
            let resolver: GatewayMediaDataURLResolver
            @State private var selectedID: String?
            init(card: RichCard, resolver: GatewayMediaDataURLResolver) {
                self.card = card
                self.resolver = resolver
                _selectedID = State(initialValue: card.frames[1].id)
            }
            var body: some View {
                let frame = card.frames[RichCardFrameScrubber.resolvedIndex(for: selectedID, in: card.frames)]
                let shownMedia = card.media[0].replacingImageSource(frame.source, caption: frame.label)
                VStack(alignment: .leading, spacing: 14) {
                    Text(verbatim: "Hermes · Browser Agent")
                        .scaledFont(.headline)
                        .foregroundStyle(.secondary)
                    RichInfoCardFrame(title: card.title, source: card.source) {
                        VStack(alignment: .leading, spacing: 12) {
                            if let imageSource = shownMedia.imageSource {
                                RichCardImage(source: imageSource, liveSlot: "browser-agent#0") { phase in
                                    if case .success(let image) = phase {
                                        image.resizable().scaledToFit()
                                    } else {
                                        Color.secondary.opacity(0.12).frame(height: 180)
                                    }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            RichCardFrameScrubber(frames: card.frames, selectedFrameID: $selectedID)
                        }
                    }
                    .environment(\.gatewayMediaFiles, resolver)
                    Spacer()
                }
                .padding(20)
                .frame(width: 393, height: 520)
                .background(Color(.systemGroupedBackground))
            }
        }

        let inlineRenderer = ImageRenderer(content: ScrubbedInlinePreview(card: card, resolver: resolver))
        inlineRenderer.scale = 3.0
        if let png = inlineRenderer.uiImage?.pngData() {
            try png.write(to: outDir.appendingPathComponent("pr-live-frames-inline.png"))
        }

        // Screenshot 2: Floating live card overlay with live agent screenshot + frame history scrubber!
        let controller = FloatingLiveCardController()
        addTeardownBlock { @MainActor in controller.dismiss() }
        controller.expanded = true
        controller.corner = .bottomTrailing
        controller.float(
            card,
            dashboardID: UUID(),
            profile: "default",
            sessionID: "demo-chat",
            sessionIDs: ["demo-chat"],
            chatTitle: "Browser Agent",
            gatewayResolver: resolver
        )
        let floatingScene = ZStack {
            Color(.systemGroupedBackground)
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(verbatim: "Chats")
                        .scaledFont(.largeTitle.weight(.bold))
                    Spacer()
                }
                ForEach(["Deploy production API", "Quarterly planning", "Home automation"], id: \.self) { row in
                    HStack {
                        Circle().fill(Color.secondary.opacity(0.2)).frame(width: 36, height: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: row).scaledFont(.subheadline.weight(.semibold))
                            Text(verbatim: "Updated just now").scaledFont(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                }
                Spacer()
            }
            .padding(20)

            FloatingLiveCardOverlay(controller: controller, onOpenChat: { _ in })
        }
        .frame(width: 393, height: 780)
        let floatingRenderer = ImageRenderer(content: floatingScene)
        floatingRenderer.scale = 3.0
        if let png = floatingRenderer.uiImage?.pngData() {
            try png.write(to: outDir.appendingPathComponent("pr-live-frames-floating.png"))
        }
    }
}
