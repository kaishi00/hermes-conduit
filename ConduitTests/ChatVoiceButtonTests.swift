//
//  ChatVoiceButtonTests.swift
//  ConduitTests
//
//  What the composer's mic does (Chat voice button), and where the
//  chat's call is.
//  An extension of an existing class, so CI plans no new test class.
//

import SwiftUI
import UIKit
import XCTest
@testable import Conduit

extension ComposerFullEditorTests {
    func testChatVoiceButtonDefaultsToDictation() {
        // The mic dictated before it had a choice (issue 4082).
        XCTAssertEqual(ChatVoiceButtonAction.resolved(profile: nil, app: nil), .dictation)
    }

    func testChatVoiceButtonProfileChoiceWinsOverTheApps() {
        XCTAssertEqual(ChatVoiceButtonAction.resolved(profile: nil, app: "voice_message"), .voiceMessage)
        XCTAssertEqual(ChatVoiceButtonAction.resolved(profile: "dictation", app: "voice_message"), .dictation)
        XCTAssertEqual(ChatVoiceButtonAction.resolved(profile: "voice_message", app: "dictation"), .voiceMessage)
    }

    func testChatVoiceButtonSkipsChoicesThisBuildCantDo() {
        // A newer build's value reads as the next choice down.
        XCTAssertEqual(ChatVoiceButtonAction.resolved(profile: "telepathy", app: "voice_message"), .voiceMessage)
        XCTAssertEqual(ChatVoiceButtonAction.resolved(profile: "telepathy", app: "telepathy"), .dictation)
        XCTAssertNil(ChatVoiceButtonAction.offeredChoice("telepathy"))
        XCTAssertNil(ChatVoiceButtonAction.offeredChoice(nil))
        XCTAssertEqual(ChatVoiceButtonAction.offeredChoice("dictation"), .dictation)
        XCTAssertEqual(ChatVoiceButtonAction.offered, [.dictation, .voiceMessage])
    }

    func testAnOlderBuildsLiveCallChoiceReadsAsTheMicsDictation() {
        // Before issue 4082 the round button could be the call, with the
        // composer's mic dictating beside it: that mic still dictates, and
        // the call is the round button's whatever the choice.
        XCTAssertEqual(ChatVoiceButtonAction.resolved(profile: "live_call", app: nil), .dictation)
        XCTAssertEqual(ChatVoiceButtonAction.resolved(profile: "live_call", app: "voice_message"), .dictation)
        XCTAssertEqual(ChatVoiceButtonAction.resolved(profile: nil, app: "live_call"), .dictation)
        XCTAssertEqual(ChatVoiceButtonAction.offeredChoice("live_call"), .dictation)
    }

    func testAHeldPressRecordsOnlyForTheChatItBeganIn() {
        // A chat opened during the hold's delay never gets the recording.
        XCTAssertTrue(ComposerVoiceMessageButton.pressStarts(pressedIn: "a", open: "a"))
        XCTAssertFalse(ComposerVoiceMessageButton.pressStarts(pressedIn: "a", open: "b"))
        XCTAssertFalse(ComposerVoiceMessageButton.pressStarts(pressedIn: "a", open: nil))
    }

    func testAnotherChatsRecordingNeverShowsAsThisMicsSend() {
        // A locked message still sending after a switch stays that chat's:
        // the open chat's mic is Record, dimmed, not the other's Send.
        XCTAssertTrue(ComposerVoiceMessageButton.ownsRecording(recorderSession: nil, isActive: false, sessionID: "b"))
        XCTAssertTrue(ComposerVoiceMessageButton.ownsRecording(recorderSession: "b", isActive: true, sessionID: "b"))
        XCTAssertFalse(ComposerVoiceMessageButton.ownsRecording(recorderSession: "a", isActive: true, sessionID: "b"))
        XCTAssertFalse(ComposerVoiceMessageButton.canAct(canRecord: true, isActive: true, isHeld: false, isLocked: false))
    }

    func testTheComposersOneMicFollowsTheChoiceKeyboardUpOrDown() {
        // Issue 3807: one mic, doing what Chat voice button says; a chat
        // beside the one on screen dictates, as voice messages go to the
        // chat on screen.
        XCTAssertEqual(ComposerBar.micAction(.voiceMessage, writesToChatOnScreen: true), .voiceMessage)
        XCTAssertEqual(ComposerBar.micAction(.dictation, writesToChatOnScreen: true), .dictation)
        XCTAssertEqual(ComposerBar.micAction(.voiceMessage, writesToChatOnScreen: false), .dictation)
        // It shows but while dictation's Stop holds Send's slot, or while a
        // tapped voice message, with its own Stop and Send, has the composer.
        XCTAssertTrue(ComposerBar.showsMic(holdsSendSlot: false, showsVoiceMessage: false, micHoldsVoiceMessage: false))
        XCTAssertFalse(ComposerBar.showsMic(holdsSendSlot: true, showsVoiceMessage: false, micHoldsVoiceMessage: false))
        XCTAssertFalse(ComposerBar.showsMic(holdsSendSlot: false, showsVoiceMessage: true, micHoldsVoiceMessage: false))
        // One held or locked on it keeps it, under the finger, as its Send.
        XCTAssertTrue(ComposerBar.showsMic(holdsSendSlot: false, showsVoiceMessage: true, micHoldsVoiceMessage: true))
        // A voice message's glyph isn't a mic, so it never reads as the
        // keyboard's dictation.
        XCTAssertNotEqual(ChatVoiceButtonAction.voiceMessage.symbol, ChatVoiceButtonAction.dictation.symbol)
    }

    func testTheVoiceMessageMicTakesAPressOnlyForItsOwnRecording() {
        XCTAssertTrue(ComposerVoiceMessageButton.canAct(canRecord: true, isActive: false, isHeld: false, isLocked: false))
        XCTAssertFalse(ComposerVoiceMessageButton.canAct(canRecord: false, isActive: false, isHeld: false, isLocked: false))
        // A tapped recording is the bar's to stop and send.
        XCTAssertFalse(ComposerVoiceMessageButton.canAct(canRecord: true, isActive: true, isHeld: false, isLocked: false))
        // Held, it takes the release; locked, it is the Send.
        XCTAssertTrue(ComposerVoiceMessageButton.canAct(canRecord: true, isActive: true, isHeld: true, isLocked: false))
        XCTAssertTrue(ComposerVoiceMessageButton.canAct(canRecord: true, isActive: true, isHeld: false, isLocked: true))
    }

    func testVoiceMessagePromptCarriesItsLengthAndWords() {
        XCTAssertEqual(
            VoiceMessage.promptText(duration: 14.4, transcript: "  Pick up milk  "),
            "[Voice message, 0:14. Transcript:]\nPick up milk"
        )
        XCTAssertEqual(
            VoiceMessage.promptText(duration: 61, transcript: ""),
            "[Voice message, 1:01. No transcript: listen to the attached audio file if you can.]"
        )
        XCTAssertEqual(VoiceMessage.durationLabel(3_723), "1:02:03")
    }

    func testVoiceMessageBubbleReadsBackItsPrompt() throws {
        let sent = VoiceMessage.promptText(duration: 14, transcript: "Pick up milk\nand eggs")
        let parsed = try XCTUnwrap(VoiceMessage.parse(sent))
        XCTAssertEqual(parsed.duration, "0:14")
        XCTAssertEqual(parsed.transcript, "Pick up milk\nand eggs")
        let partial = try XCTUnwrap(VoiceMessage.parse(VoiceMessage.promptText(duration: 14, transcript: "Pick up", complete: false)))
        XCTAssertEqual(partial.duration, "0:14")
        XCTAssertEqual(partial.transcript, "Pick up", "a kept message's words so far still read as its transcript")
        XCTAssertTrue(VoiceMessage.promptText(duration: 14, transcript: "Pick up", complete: false).contains("Partial transcript"))
        let silent = try XCTUnwrap(VoiceMessage.parse(VoiceMessage.promptText(duration: 3, transcript: "")))
        XCTAssertEqual(silent.transcript, "")
        // Typed text that merely mentions one is not a voice message.
        XCTAssertNil(VoiceMessage.parse("I sent a [Voice message, 0:14] earlier"))
        XCTAssertNil(VoiceMessage.parse("Hello"))
    }

    func testVoiceMessageFilesAreKnownByTheirName() {
        XCTAssertTrue(VoiceMessage.isVoiceMessageFile("voice-message-20261022-211500.m4a"))
        XCTAssertTrue(VoiceMessage.isVoiceMessageFile("/tmp/ABC-voice-message-20261022-211500.m4a"))
        XCTAssertFalse(VoiceMessage.isVoiceMessageFile("podcast.m4a"))
    }

    func testVoiceMessageCopiesWhatWasSaid() {
        let message = ChatMessage(
            id: "1",
            role: .user,
            content: VoiceMessage.promptText(duration: 5, transcript: "Call Mona"),
            timestamp: "ts-1"
        )
        XCTAssertEqual(UserMessageCopyButton.copyText(for: message), "Call Mona")
    }

    func testBigButtonCentresOnATallerRestingComposer() {
        // Level with a one-line bar, as before.
        XCTAssertEqual(V2ConversationScreen.voiceButtonBottomPadding(restingComposerHeight: 0), 10)
        XCTAssertEqual(V2ConversationScreen.voiceButtonBottomPadding(restingComposerHeight: 56), 10)
        // A bar 20 pt taller (a large Text Size) lifts it by half that.
        XCTAssertEqual(V2ConversationScreen.voiceButtonBottomPadding(restingComposerHeight: 76), 20)
    }

    func testBigButtonSitsLevelWithTheBottomOfAComposerThatStaysExpanded() {
        // A bar last measured taller no longer lifts it.
        XCTAssertEqual(V2ConversationScreen.voiceButtonBottomPadding(restingComposerHeight: 76, composerStaysExpanded: true), 10)
    }

    func testComposerRestsOnIPhoneAndStaysExpandedOnMacAndWideIPad() {
        // An iPhone rests however wide, a Pro Max in landscape too.
        XCTAssertFalse(ComposerLayout.staysExpanded(width: 932, idiom: .phone, onMac: false))
        // An iPad with the room stays expanded; a narrow split rests.
        XCTAssertTrue(ComposerLayout.staysExpanded(width: 744, idiom: .pad, onMac: false))
        XCTAssertTrue(ComposerLayout.staysExpanded(width: ComposerLayout.expandedMinimumWidth, idiom: .pad, onMac: false))
        XCTAssertFalse(ComposerLayout.staysExpanded(width: 507, idiom: .pad, onMac: false))
        // A Mac stays expanded at any width.
        XCTAssertTrue(ComposerLayout.staysExpanded(width: 400, idiom: .pad, onMac: true))
    }

    func testComposerKeepsFocusAfterSendOnMacAndOnAnIPadWithAHardwareKeyboard() {
        // Typing carries on into the next message, as in a desktop client:
        // on a Mac, and with a hardware keyboard on an iPad or an iPhone
        // (issue 3191).
        XCTAssertTrue(ComposerLayout.keepsFocusAfterSend(onMac: true, hardwareKeyboard: false))
        XCTAssertTrue(ComposerLayout.keepsFocusAfterSend(onMac: false, hardwareKeyboard: true))
        // The on-screen keyboard goes, so the reply has the screen.
        XCTAssertFalse(ComposerLayout.keepsFocusAfterSend(onMac: false, hardwareKeyboard: false))
    }

    func testMacCallsFromTheHeaderAndKeepsTheRoundButtonForItsOtherJobs() {
        // Issue 1534: on a Mac the call is in the chat's header, as a
        // desktop client has it, and the round button goes.
        XCTAssertTrue(ChatVoiceButtonAction.headerCallButton(onMac: true))
        XCTAssertFalse(ChatVoiceButtonAction.roundButtonBeside(onMac: true))
        // An iPhone or iPad: the round button is always the call (issue
        // 4082), and the header has no second call button.
        XCTAssertTrue(ChatVoiceButtonAction.roundButtonBeside(onMac: false))
        XCTAssertFalse(ChatVoiceButtonAction.headerCallButton(onMac: false))
    }

    func testRoundComposerControlsTapAt44PointsWithoutOverlapping() {
        // Issues 2525, 3933: every 32 pt round control carries 6 pt of real
        // hit padding on each side (44 pt frame), so side-by-side controls at
        // spacing 0 keep 12 pt between visual faces with zero overlap.
        XCTAssertEqual(ComposerBar.controlHitPadding, ComposerBar.controlSpacing / 2)
        XCTAssertGreaterThanOrEqual(ComposerBar.controlHitSize, 44)
        XCTAssertEqual(ComposerBar.controlSize + ComposerBar.controlHitPadding * 2, ComposerBar.controlHitSize)
        let first = CGRect(x: 0, y: 0, width: ComposerBar.controlHitSize, height: ComposerBar.controlHitSize)
        let neighbour = first.offsetBy(dx: ComposerBar.controlHitSize, dy: 0)
        XCTAssertLessThanOrEqual(first.maxX, neighbour.minX)
        // Visual gap between the 32 pt faces of adjacent 44 pt controls.
        let visualGap = (neighbour.minX + ComposerBar.controlHitPadding) - (first.maxX - ComposerBar.controlHitPadding)
        XCTAssertEqual(visualGap, ComposerBar.controlSpacing)
        // The resting Stop with no mic beside it: its own 6 pt hit padding
        // ends at the field's edge (#2657); beside the mic, both controls'
        // hit paddings already make the 12 pt visual gap, with no extra
        // leading padding (#4070).
        let stopVisualClearance = ComposerBar.restingRowSpacing + ComposerBar.controlHitPadding
        XCTAssertGreaterThanOrEqual(stopVisualClearance, ComposerBar.controlSpacing / 2)
        let glyph = CGRect(x: 0, y: 0, width: 28, height: 28)
        let dismiss = ComposerBar.dismissHitShape.path(in: glyph).boundingRect
        XCTAssertGreaterThanOrEqual(dismiss.width, 44)
        XCTAssertGreaterThanOrEqual(dismiss.height, 44)
    }

    @MainActor
    func testComposerBarSendAndAttachMenusHaveReal44PointHitFramesWithoutFlexGesture() throws {
        try assertSendAndAttachTakeTouches { $0.prefillComposer("Hello") }
    }

    /// Send with a file has no other ways to send, so it was a plain
    /// SwiftUI button, which never got the tap on some iPhones while the
    /// menu it is for words did (issue 4716). It's that menu's button too.
    @MainActor
    func testSendWithAFileTakesTouchesAsSendWithWordsDoes() throws {
        try assertSendAndAttachTakeTouches { appState in
            let photo = Attachment(
                id: "photo", name: "photo.jpg", uri: "file:///tmp/photo.jpg", mimeType: "image/jpeg", kind: .image
            )
            appState.composerDraftStore.save(
                ComposerDraft(text: "", attachments: [photo]), for: appState.composerDraftKeyOnScreen
            )
        }
    }

    func testEveryWayToSendIsTheMenuAndStopIsNot() {
        for action in [ComposerAction.send, .steer, .interrupt, .queue] {
            XCTAssertTrue(ComposerBar.sendsFromMenu(action), "\(action)")
        }
        XCTAssertFalse(ComposerBar.sendsFromMenu(.stop))
        XCTAssertFalse(ComposerBar.sendsFromMenu(.unavailable))
    }

    @MainActor
    private func assertSendAndAttachTakeTouches(staging stage: (AppState) -> Void) throws {
        // Issue 3933: putting `.conduitGlassControl` outside a 32 pt `Menu`
        // clipped UIKit's `HostingUIButton` to 32 x 32 (defeating an outset
        // `contentShape`) and attached `_UIFlexInteractionPanGestureRecognizer`.
        let suite = "ChatVoiceButtonTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("No test defaults") }
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.activeSessionId = "send-hit-test"
        appState.turnState = .idle
        stage(appState)

        let host = UIHostingController(
            rootView: ComposerBar(appState: appState)
                .environment(\.composerStaysExpanded, true)
                .environment(\.v2ComposerRests, false)
        )
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 320)
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 320))
        }
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        func collectViews(in root: UIView) -> [UIView] {
            var result: [UIView] = [root]
            for child in root.subviews { result.append(contentsOf: collectViews(in: child)) }
            return result
        }

        let deadline = Date().addingTimeInterval(5)
        var buttons: [UIButton] = []
        while Date() < deadline {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            buttons = collectViews(in: window).compactMap { $0 as? UIButton }.filter {
                let frame = $0.convert($0.bounds, to: window)
                return frame.width >= 20 && frame.height >= 20
            }
            // Wait until both Attach (leftmost) and Send (rightmost) Menu buttons
            // are mounted and their insertion transition has settled to full opacity.
            if buttons.count >= 2,
               let rightmost = buttons.max(by: { $0.convert($0.bounds, to: window).maxX < $1.convert($1.bounds, to: window).maxX }),
               rightmost.convert(rightmost.bounds, to: window).maxX > 300,
               (rightmost.superview?.alpha ?? 1) >= 0.99 {
                break
            }
        }

        let attachButton = try XCTUnwrap(
            buttons.min(by: { $0.convert($0.bounds, to: window).minX < $1.convert($1.bounds, to: window).minX }),
            "expected Attach HostingUIButton in ComposerBar"
        )
        let sendButton = try XCTUnwrap(
            buttons.max(by: { $0.convert($0.bounds, to: window).maxX < $1.convert($1.bounds, to: window).maxX }),
            "expected Send HostingUIButton in ComposerBar"
        )
        let attachFrame = attachButton.convert(attachButton.bounds, to: window)
        let sendFrame = sendButton.convert(sendButton.bounds, to: window)

        XCTAssertGreaterThanOrEqual(attachFrame.width, 44, "Attach button width clipped: \(attachFrame)")
        XCTAssertGreaterThanOrEqual(attachFrame.height, 44, "Attach button height clipped: \(attachFrame)")
        XCTAssertGreaterThan(sendFrame.maxX, 340, "the last button isn't Send, at the row's end: \(sendFrame)")
        XCTAssertGreaterThanOrEqual(sendFrame.width, 44, "Send button width clipped: \(sendFrame)")
        XCTAssertGreaterThanOrEqual(sendFrame.height, 44, "Send button height clipped: \(sendFrame)")
        XCTAssertNotEqual(attachButton, sendButton)

        // All four outer aprons (5 pt outside the 32 pt visual circle) must
        // hit-test directly to their own UIButton, not fall through: Send's
        // and Attach's alike (#4070).
        for (name, button, frame) in [("Send", sendButton, sendFrame), ("Attach", attachButton, attachFrame)] {
            let apronPoints = [
                CGPoint(x: frame.midX, y: frame.minY + 1),
                CGPoint(x: frame.midX, y: frame.maxY - 1),
                CGPoint(x: frame.minX + 1, y: frame.midY),
                CGPoint(x: frame.maxX - 1, y: frame.midY),
            ]
            for point in apronPoints {
                let hit = window.hitTest(point, with: nil)
                XCTAssertTrue(
                    hit === button || (hit?.isDescendant(of: button) ?? false),
                    "expected \(name) button at outer apron \(point) (frame \(frame)), hit \(String(describing: hit))"
                )
            }
        }

        // No interactive Liquid Glass flex interaction or gesture recognizer
        // should be attached by the composer's controls.
        let allViews = collectViews(in: window)
        let flexInteractions = allViews.flatMap(\.interactions).map { String(describing: type(of: $0)) }.filter {
            $0.contains("FlexInteraction")
        }
        XCTAssertTrue(flexInteractions.isEmpty, "unexpected Liquid Glass flex interactions: \(flexInteractions)")
        let flexRecognizers = allViews.flatMap { $0.gestureRecognizers ?? [] }.map { String(describing: type(of: $0)) }.filter {
            $0.contains("FlexInteraction")
        }
        XCTAssertTrue(flexRecognizers.isEmpty, "unexpected Liquid Glass flex gesture recognizers: \(flexRecognizers)")
    }

    /// Dictation's Stop in Send's place lays out at the 44 pt the round
    /// controls tap at, with no Liquid Glass flex interaction (#4070, from
    /// #4056 / issue 3933).
    @MainActor
    func testDictationStopHasA44PointHitFrameWithoutFlexGesture() {
        var measuredFrame: CGRect = .zero
        let host = UIHostingController(
            rootView: ComposerDictationStopButton(dictation: ComposerDictationService())
                .background(
                    GeometryReader { proxy in
                        Color.clear.onAppear { measuredFrame = proxy.frame(in: .global) }
                            .onChange(of: proxy.frame(in: .global)) { _, frame in measuredFrame = frame }
                    }
                )
        )
        host.safeAreaRegions = []
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 200)
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 200))
        }
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let size = host.sizeThatFits(in: CGSize(width: 393, height: 200))
        XCTAssertGreaterThanOrEqual(size.height, 44, "dictation Stop height clipped: \(size)")
        XCTAssertEqual(size.height, ComposerBar.controlHitSize, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(size.width, 44, "dictation Stop width clipped: \(size)")
        XCTAssertEqual(measuredFrame.height, ComposerBar.controlHitSize, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(measuredFrame.width, 112 + ComposerBar.controlHitPadding * 2)

        func collectViews(in root: UIView) -> [UIView] {
            [root] + root.subviews.flatMap { collectViews(in: $0) }
        }
        let allViews = collectViews(in: window)
        let flexInteractions = allViews.flatMap(\.interactions).map { String(describing: type(of: $0)) }.filter {
            $0.contains("FlexInteraction")
        }
        XCTAssertTrue(flexInteractions.isEmpty, "unexpected Liquid Glass flex interactions: \(flexInteractions)")
        let flexRecognizers = allViews.flatMap { $0.gestureRecognizers ?? [] }.map { String(describing: type(of: $0)) }.filter {
            $0.contains("FlexInteraction")
        }
        XCTAssertTrue(flexRecognizers.isEmpty, "unexpected Liquid Glass flex gesture recognizers: \(flexRecognizers)")
    }

    func testComposerKeepsTheRoundButtonsSpotOnlyWhereItStands() {
        // Beside a resting or expanded composer, the button's 84 pt.
        XCTAssertEqual(ComposerBar.trailingInset(keepsButtonSpot: true, roundButtonBeside: true, restsWhenIdle: true), 84)
        // A Mac whose call is in the header: the leading side's 16 pt.
        XCTAssertEqual(ComposerBar.trailingInset(keepsButtonSpot: true, roundButtonBeside: false, restsWhenIdle: true), 16)
        // A composer in use, or V1's, as before. A voice message held on
        // the composer's mic needs no spot beside it (issue 4082).
        XCTAssertEqual(ComposerBar.trailingInset(keepsButtonSpot: false, roundButtonBeside: true, restsWhenIdle: true), 12)
        XCTAssertEqual(ComposerBar.trailingInset(keepsButtonSpot: false, roundButtonBeside: true, restsWhenIdle: false), 14)
    }

    func testChatKeepsTheOnlyCallBarWhileTypingBesideTheList() {
        // One column: typing hides the bar, as before.
        XCTAssertTrue(ChatView.showsMinimisedCallBar(composerTyping: false, besideList: false))
        XCTAssertFalse(ChatView.showsMinimisedCallBar(composerTyping: true, besideList: false))
        // Beside the list, which leaves its bar to the chat's, it stays.
        XCTAssertTrue(ChatView.showsMinimisedCallBar(composerTyping: true, besideList: true))
        XCTAssertTrue(ChatView.showsMinimisedCallBar(composerTyping: false, besideList: true))
    }

    func testMacOpensConversationsReadyToTypeAndPastesFromTheTranscript() {
        // Issue 1692: a Mac focuses the composer of a chat or room that
        // opens, and ⌘V in its transcript pastes there.
        XCTAssertTrue(ComposerLayout.focusesOnOpen(onMac: true))
        XCTAssertTrue(ComposerLayout.transcriptTakesPaste(onMac: true))
        // An iPhone or iPad keeps the keyboard down until the field is tapped.
        XCTAssertFalse(ComposerLayout.focusesOnOpen(onMac: false))
        XCTAssertFalse(ComposerLayout.transcriptTakesPaste(onMac: false))
    }

    func testComposerMicKeepsItsLookThroughAShortResync() {
        // Every return to the app reads the chat back: through a resync
        // shorter than the grace the mic keeps its look (a tap does nothing:
        // canDictate stays false), after it it dims.
        XCTAssertTrue(ComposerBar.dictateLooksAvailable(composerIsEnabled: true, composerWaitsForResync: false, isVoiceInUse: false, resyncOutlastedGrace: false))
        XCTAssertTrue(ComposerBar.dictateLooksAvailable(composerIsEnabled: false, composerWaitsForResync: true, isVoiceInUse: false, resyncOutlastedGrace: false))
        XCTAssertFalse(ComposerBar.dictateLooksAvailable(composerIsEnabled: false, composerWaitsForResync: true, isVoiceInUse: false, resyncOutlastedGrace: true))
        // Off for another reason (an offline copy, a chat being made): dim at once.
        XCTAssertFalse(ComposerBar.dictateLooksAvailable(composerIsEnabled: false, composerWaitsForResync: false, isVoiceInUse: false, resyncOutlastedGrace: false))
        // Voice has the microphone: dim, resync or not.
        XCTAssertFalse(ComposerBar.dictateLooksAvailable(composerIsEnabled: false, composerWaitsForResync: true, isVoiceInUse: true, resyncOutlastedGrace: false))
        XCTAssertFalse(ComposerBar.dictateLooksAvailable(composerIsEnabled: true, composerWaitsForResync: false, isVoiceInUse: true, resyncOutlastedGrace: false))
        XCTAssertEqual(ComposerDictation.tap(isCapturing: false, isStarting: false, canDictate: false), .nothing)
        XCTAssertEqual(ResyncGrace.duration, .milliseconds(500))
    }

    func testAttachTakesFilesWhileTheChatIsReadBack() {
        // Files are staged on the phone: Attach works through the whole
        // read back of a return, and Send waits for the chat.
        XCTAssertTrue(ComposerBar.takesAttachments(composerIsEnabled: false, composerWaitsForResync: true))
        XCTAssertTrue(ComposerBar.takesAttachments(composerIsEnabled: true, composerWaitsForResync: false))
        // Off for another reason (an offline copy, a chat being made): off.
        XCTAssertFalse(ComposerBar.takesAttachments(composerIsEnabled: false, composerWaitsForResync: false))
        // A file staging while the read back binds the chat a new runtime id
        // still lands: its draft is the same chat's.
        let editor = UUID()
        let before = ComposerDraftKey(dashboard: nil, profile: "default", sessionID: "runtime-1")
        let after = ComposerDraftKey(dashboard: nil, profile: "default", sessionID: "runtime-2")
        let origin = ComposerBar.photoImportContext(editorIdentity: editor, draftKey: before, attachmentGeneration: 3)
        XCTAssertTrue(ComposerBar.shouldAcceptAsyncAttachmentCompletion(
            startedIn: origin, currentEditorIdentity: editor, currentDraftKey: after,
            currentAttachmentGeneration: 3, sameChat: { _, _ in true }
        ))
        // Another chat, a new editor or a cleared draft still drops it.
        XCTAssertFalse(ComposerBar.shouldAcceptAsyncAttachmentCompletion(
            startedIn: origin, currentEditorIdentity: editor, currentDraftKey: after, currentAttachmentGeneration: 3
        ))
        XCTAssertFalse(ComposerBar.shouldAcceptAsyncAttachmentCompletion(
            startedIn: origin, currentEditorIdentity: UUID(), currentDraftKey: before,
            currentAttachmentGeneration: 3, sameChat: { _, _ in true }
        ))
        XCTAssertFalse(ComposerBar.shouldAcceptAsyncAttachmentCompletion(
            startedIn: origin, currentEditorIdentity: editor, currentDraftKey: before,
            currentAttachmentGeneration: 4, sameChat: { _, _ in true }
        ))
    }

    func testACallTapWhileTheChatIsReadBackStartsOnlyInTheChatItWasTappedIn() {
        let chat = ComposerDraftKey(dashboard: nil, profile: "default", sessionID: "stored-a")
        let other = ComposerDraftKey(dashboard: nil, profile: "default", sessionID: "stored-b")
        let held = ResyncHeldTap(navigation: 4, chat: chat)
        XCTAssertTrue(held.fires(navigation: 4, chat: chat))
        // The user moved to another chat, or back to the same one, meanwhile.
        XCTAssertFalse(held.fires(navigation: 5, chat: chat))
        XCTAssertFalse(held.fires(navigation: 4, chat: other))
        // Past the limit it never fires, whenever the read back ends.
        XCTAssertFalse(held.fires(navigation: 4, chat: chat, now: held.at + .seconds(11)))
        XCTAssertTrue(held.fires(navigation: 4, chat: chat, now: held.at + .seconds(9)))
        XCTAssertTrue(held.isFor(navigation: 4, chat: chat))
        XCTAssertFalse(held.isFor(navigation: 4, chat: other))
        // The read back named the chat's stored id: still the chat tapped in.
        XCTAssertTrue(held.fires(navigation: 4, chat: other, sameChat: { _, _ in true }))
        XCTAssertFalse(held.fires(navigation: 5, chat: other, sameChat: { _, _ in true }))
        XCTAssertEqual(ResyncGrace.heldTapLimit, .seconds(10))
    }

    func testSendAndThePlaceholderKeepTheirLookThroughAShortResyncInTheSameChat() {
        // Every return to the app reads the chat back: Send and the
        // placeholder hold what they showed before it, in that chat only.
        let chat = ComposerDraftKey(dashboard: nil, profile: "default", sessionID: "stored-a")
        let other = ComposerDraftKey(dashboard: nil, profile: "default", sessionID: "stored-b")
        let settled = ComposerSettledLook(draftKey: chat, action: .send, placeholder: "Message Hermes…", shortPlaceholder: "Message…")
        XCTAssertEqual(ComposerBar.heldLook(settled, draftKey: chat, holds: true), settled)
        // Past the grace, or outside a resync: the live look.
        XCTAssertNil(ComposerBar.heldLook(settled, draftKey: chat, holds: false))
        // Another chat opening has a resync of its own: never this chat's look.
        XCTAssertNil(ComposerBar.heldLook(settled, draftKey: other, holds: true))
        XCTAssertNil(ComposerBar.heldLook(nil, draftKey: chat, holds: true))
    }

    func testExpandedComposerBesideTheBigButtonLeavesVoiceAndItsMicToIt() {
        // The big button beside it offers voice, so the slot keeps Send.
        XCTAssertEqual(ComposerBar.trailingControl(action: .unavailable, showsVoiceButton: false), .action)
        // An empty draft shows Send dimmed, not the lock of a composer
        // that can't send; a reconnecting one, an offline copy or a chat still
        // being made (composerIsEnabled false) keeps the lock.
        XCTAssertTrue(ComposerBar.showsEmptyDraftSend(action: .unavailable, voiceButtonBeside: true, composerIsEnabled: true))
        XCTAssertFalse(ComposerBar.showsEmptyDraftSend(action: .unavailable, voiceButtonBeside: true, composerIsEnabled: false))
        XCTAssertFalse(ComposerBar.showsEmptyDraftSend(action: .unavailable, voiceButtonBeside: false, composerIsEnabled: true))
        XCTAssertFalse(ComposerBar.showsEmptyDraftSend(action: .send, voiceButtonBeside: true, composerIsEnabled: true))
        // The row keeps its one mic beside the round call button (issue
        // 4082), and gives it up only to dictation's Stop.
        XCTAssertTrue(ComposerBar.showsMic(holdsSendSlot: false, showsVoiceMessage: false, micHoldsVoiceMessage: false))
        XCTAssertFalse(ComposerBar.showsMic(holdsSendSlot: true, showsVoiceMessage: false, micHoldsVoiceMessage: false))
    }

    func testProfileVoicePreferencesKeepTheChatVoiceButton() throws {
        var preferences = VoiceProfilePreferences()
        preferences.chatVoiceButton = "dictation"
        let data = try JSONEncoder().encode(preferences)
        XCTAssertEqual(try JSONDecoder().decode(VoiceProfilePreferences.self, from: data).chatVoiceButton, "dictation")
        // Older blobs have no choice: the app's applies.
        let old = try JSONDecoder().decode(VoiceProfilePreferences.self, from: Data("{}".utf8))
        XCTAssertNil(old.chatVoiceButton)
    }
}
