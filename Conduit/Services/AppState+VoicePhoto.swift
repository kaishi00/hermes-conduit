//
//  AppState+VoicePhoto.swift
//  Conduit
//
//  A photo taken with a voice screen's Camera. It waits on the
//  conversation's chat as Ask Hermes About Screen's screenshot does
//  (`setPendingScreenshot`), so the next turn sent there carries it to
//  Hermes, and a live call hears quietly that it's there. Gemini Live and
//  Qwen Live also get it on their own socket and can answer about it at
//  once; GPT-Live, Grok Live and Local Live take no pictures, so they send
//  questions about it to Hermes. Classic voice's every turn goes to Hermes,
//  which sees it with the next one.
//

import UIKit

/// Where a voice screen's photo goes, settled when the Camera opens: a
/// chat or call that changes while the camera is up or the photo saves
/// doesn't get it.
struct VoicePhotoTarget: Equatable {
    let chat: String?
    let dashboard: UUID?
    let callThread: VoiceThreadTarget?
    var localVideoGrant: UUID? = nil
}

extension VoiceThreadTarget {
    /// The same call conversation, though its stored id may have been
    /// learned since (the supervisor fills that in place).
    func isSameConversation(as other: VoiceThreadTarget?) -> Bool {
        guard let other else { return false }
        return runtimeSessionID == other.runtimeSessionID && profile == other.profile
    }
}

extension AppState {
    /// The conversation a Camera tap belongs to.
    var voicePhotoTarget: VoicePhotoTarget {
        VoicePhotoTarget(chat: activeSessionId, dashboard: activeDashboardID, callThread: voiceBackgroundJobSupervisor.liveThread,
                         localVideoGrant: localLiveVideoSupported ? activeLocalLiveSession?.videoEpoch : nil)
    }

    /// The voice screens' Camera: puts the photo on the conversation's
    /// chat as it was when the Camera opened (`target`). Returns what to
    /// tell the user when it couldn't, nil when it's there.
    func addVoicePhoto(_ image: UIImage, for target: VoicePhotoTarget) async -> String? {
        let limit = AttachmentSizeLimit.clampedMegabytes(
            UserDefaults.standard.integer(forKey: AttachmentSizeLimit.preferenceKey)
        )
        let classicChat = target.chat
        let dashboard = target.dashboard
        let callThread = target.callThread
        // The model's small copy is made off the main thread with the photo.
        // A call that takes no photos (a Token Plan's Qwen) gets none.
        let wantsFrame = livePhotoController?.takesPhotos == true
        let (outcome, frame) = await Task.detached(priority: .userInitiated) {
            (ComposerBar.stageCapturedPhoto(image, limitMegabytes: limit),
             wantsFrame ? LiveVoicePhotoFrame.jpeg(from: image) : nil)
        }.value
        let photo: Attachment
        switch outcome {
        case .staged(let staged):
            photo = staged
        case .tooLarge(let name):
            return AttachmentSizeLimit.tooLargeMessage(names: [name], megabytes: limit)
        case .failed:
            return AppLocalization.string("Conduit couldn't save the photo. Try again.", table: .voice)
        }
        guard activeDashboardID == dashboard else {
            Self.deleteStagedScreenshot(photo)
            return Self.voicePhotoMovedOnMessage
        }
        if liveVoiceCallActiveForTesting ?? isLiveVoiceCallActive {
            return await addPhotoToLiveCall(photo, frame: frame, thread: callThread, dashboard: dashboard, grant: target.localVideoGrant)
        }
        // Classic voice talks in the chat on screen: its next turn carries it.
        guard isVoiceInUse, let sessionID = activeSessionId, sessionID == classicChat, activeRoomSurface == nil else {
            Self.deleteStagedScreenshot(photo)
            // A conversation that ended or moved on while the photo saved
            // isn't a chat that failed to open.
            return classicChat == nil ? Self.voicePhotoNoChatMessage : Self.voicePhotoMovedOnMessage
        }
        setPendingScreenshot(photo, forSession: sessionID, kind: .photo)
        return nil
    }

    private static var voicePhotoNoChatMessage: String {
        AppLocalization.string("The photo goes to the chat this conversation is in, and Conduit couldn't open it. Open the chat and try again.", table: .voice)
    }

    private static var voicePhotoMovedOnMessage: String {
        AppLocalization.string("The conversation changed while the photo saved, so it wasn't added. Try again.", table: .voice)
    }

    /// The running call's conversation when its model takes pictures
    /// (Gemini, Qwen, or a vision-capable Local Live call); nil otherwise.
    private var livePhotoController: GeminiLiveConversationController? {
        if isGeminiLiveActive { return geminiLiveController }
        if isQwenLiveActive { return qwenLiveController }
        if isLocalLiveActive, localLiveController.takesPhotos { return localLiveController }
        return nil
    }

    /// Only a turn sent from the chat on screen carries an attachment, so
    /// the call's chat comes on screen first, as for a screenshot. A call
    /// with no chat yet, or one whose chat can't open, keeps nothing.
    private func addPhotoToLiveCall(_ photo: Attachment, frame: Data?, thread: VoiceThreadTarget?, dashboard: UUID?, grant: UUID?) async -> String? {
        guard let thread else {
            Self.deleteStagedScreenshot(photo)
            return AppLocalization.string("The photo goes to the call's chat. Ask for something first, so the call has a chat, then add it.", table: .voice)
        }
        // The call moved on while the photo saved: its old chat isn't opened.
        guard let current = voiceBackgroundJobSupervisor.liveThread, current.isSameConversation(as: thread) else {
            Self.deleteStagedScreenshot(photo)
            return Self.voicePhotoMovedOnMessage
        }
        if current.profile == nil, !isOpenChat(current) {
            _ = await openSession(current.storedSessionID ?? current.runtimeSessionID)
        }
        // The call may have ended, or moved on, while the chat opened.
        guard liveVoiceCallActiveForTesting ?? isLiveVoiceCallActive, activeDashboardID == dashboard,
              let now = voiceBackgroundJobSupervisor.liveThread, now.isSameConversation(as: thread) else {
            Self.deleteStagedScreenshot(photo)
            return Self.voicePhotoMovedOnMessage
        }
        guard isOpenChat(now), let sessionID = activeSessionId else {
            Self.deleteStagedScreenshot(photo)
            return Self.voicePhotoNoChatMessage
        }
        setPendingScreenshot(photo, forSession: sessionID, kind: .photo)
        // The note goes first, so a send that fails at once corrects it.
        let sameGrant = isLocalLiveActive ? (grant != nil && grant == activeLocalLiveSession?.videoEpoch) : grant == nil
        let controller = frame == nil || !sameGrant ? nil : livePhotoController.flatMap { $0.canShowPhoto ? $0 : nil }
        voiceBackgroundJobSupervisor.notePhotoShared(attachmentURI: photo.uri, seenByModel: controller != nil)
        if let controller, let frame {
            controller.showPhoto(frame) { [weak self] in
                self?.voiceBackgroundJobSupervisor.notePhotoMissedModel(attachmentURI: photo.uri)
            }
        }
        return nil
    }
}
