//
//  RichCardTests+Floating.swift
//  ConduitTests
//
//  Floating live cards (hermes-conduit#4702): corner snapping, PiP frame
//  throttling, pixel-buffer creation, live update matching across runtime and
//  durable chat IDs, pause/resume coalescing, and sign-out cleanup.
//

import CoreMedia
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
    }
}
