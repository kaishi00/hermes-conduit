//
//  LocalLivePhotoRequests.swift
//  Conduit
//
//  Local Live's request_photo: the fast model asks for a closer look, a
//  card on the call screen says why, and nothing is taken or sent until the
//  user taps. The picture goes to the call's chat at once, as Freeze's does.
//

import SwiftUI
import UIKit

@MainActor
final class LocalLivePhotoRequests: ObservableObject {
    struct Request: Equatable, Identifiable {
        /// The tool call's id.
        let id: String
        let reason: String
    }

    enum Answer: Equatable {
        /// `seen`: the fast model was sent the picture too.
        case sent(seen: Bool)
        case failed(String)
        case declined
        /// A newer request took its place.
        case superseded
        /// The last request's picture is still on its way.
        case busy
        /// Nobody would see the card: the call is minimised or the phone locked.
        case notOnScreen
        /// The call ended or the model took the request back: nothing to say.
        case withdrawn
    }

    @Published private(set) var request: Request?
    @Published private(set) var isSending = false
    /// Why the last try didn't go; the card stays for another.
    @Published private(set) var failure: String?

    private var waiting: CheckedContinuation<Answer, Never>?

    /// Shows the card and waits for what the user does with it.
    func ask(id: String, reason: String, isOnScreen: Bool) async -> Answer {
        guard isOnScreen else { return .notOnScreen }
        guard !isSending else { return .busy }
        settle(.superseded)
        return await withCheckedContinuation { continuation in
            waiting = continuation
            request = Request(id: id, reason: reason)
        }
    }

    /// Whether `asked` is still the one on the card and not being sent yet;
    /// from here its picture is.
    func startSending(_ asked: Request) -> Bool {
        guard request == asked, !isSending else { return false }
        failure = nil
        isSending = true
        return true
    }

    /// The picture went, or `failure` says why it didn't. One whose request
    /// is gone by now changes nothing.
    func finishSending(_ asked: Request, failure: String?, seen: Bool) {
        guard request == asked, isSending else { return }
        if let failure {
            isSending = false
            self.failure = failure
        } else {
            settle(.sent(seen: seen))
        }
    }

    /// Not now.
    func decline(_ asked: Request) {
        guard request == asked, !isSending else { return }
        settle(failure.map(Answer.failed) ?? .declined)
    }

    /// The model took these calls back.
    func withdraw(_ ids: [String]) {
        guard let request, ids.contains(request.id) else { return }
        settle(.withdrawn)
    }

    /// The call ended.
    func end() { settle(.withdrawn) }

    private func settle(_ answer: Answer) {
        let asked = waiting
        waiting = nil
        request = nil
        isSending = false
        failure = nil
        asked?.resume(returning: answer)
    }
}

extension LocalLivePhotoRequests.Answer {
    /// What the model reads; nil when there is no one to tell. Not UI copy,
    /// so not localized.
    var modelResult: [String: String]? {
        switch self {
        case .sent(seen: true):
            return ["status": "sent", "message": "Sent a high-resolution snapshot to Hermes."]
        case .sent(seen: false):
            return ["status": "sent", "message": "Sent a high-resolution snapshot to Hermes. You were not shown it, so do not describe it: Hermes can."]
        case .failed(let reason):
            return ["status": "failed", "message": "The photo didn't reach Hermes: \(reason)"]
        case .declined:
            return ["status": "declined", "message": "The user chose not to share a photo right now."]
        case .superseded:
            return ["status": "superseded", "message": "A newer photo request replaced this one."]
        case .busy:
            return ["status": "busy", "message": "The photo for your last request is still being sent. Ask again later if you still need another."]
        case .notOnScreen:
            return ["status": "unavailable", "message": "The call isn't on the user's screen, so they can't take a photo. Ask them to open the call in Conduit first."]
        case .withdrawn:
            return nil
        }
    }
}

extension AppState {
    /// The user's tap on the card: the picture goes to the chat the call was
    /// in when they tapped (`target`).
    func answerLocalLivePhotoRequest(_ request: LocalLivePhotoRequests.Request, with image: UIImage, for target: VoicePhotoTarget) async {
        guard localLivePhotoRequests.startSending(request) else { return }
        let failure = await freezeLocalLiveVideoSnapshot(
            image,
            for: target,
            prompt: LocalLiveProtocol.requestedPhotoPrompt(reason: request.reason),
            // The tool's answer says it instead.
            note: nil
        )
        localLivePhotoRequests.finishSending(request, failure: failure, seen: localLiveVideoSupported)
        if let failure {
            UIAccessibility.post(notification: .announcement, argument: failure)
        }
    }
}

/// The card on the call screen, while the fast model waits for a picture.
struct LocalLivePhotoRequestPanel: View {
    @ObservedObject var requests: LocalLivePhotoRequests
    /// The call's live video, whose last frame is the picture while it runs.
    let liveVideo: LocalLiveVideoController?
    let appState: AppState

    var body: some View {
        if let request = requests.request {
            Group {
                if let liveVideo {
                    WithLiveVideo(video: liveVideo) { card(request, video: liveVideo) }
                } else {
                    card(request, video: nil)
                }
            }
            .id(request.id)
        }
    }

    private func card(_ request: LocalLivePhotoRequests.Request, video: LocalLiveVideoController?) -> some View {
        LocalLivePhotoRequestCard(
            request: request,
            isSending: requests.isSending,
            failure: requests.failure,
            isStreaming: video?.isStreaming == true,
            snap: { video?.captureHighResImage() },
            appState: appState,
            onDecline: { requests.decline(request) }
        )
    }

    /// Redraws the card as live video starts, stops or gets its first frame.
    private struct WithLiveVideo<Content: View>: View {
        @ObservedObject var video: LocalLiveVideoController
        @ViewBuilder let content: () -> Content

        var body: some View { content() }
    }
}

private struct LocalLivePhotoRequestCard: View {
    let request: LocalLivePhotoRequests.Request
    let isSending: Bool
    let failure: String?
    let isStreaming: Bool
    let snap: () -> UIImage?
    let appState: AppState
    let onDecline: () -> Void

    @State private var showsCamera = false
    /// The conversation the Camera was opened for.
    @State private var target: VoicePhotoTarget?

    private static var title: String { AppLocalization.string("Hermes wants a closer look", table: .voice) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(Self.title)
                .scaledFont(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: request.reason)
                .scaledFont(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .scaledFont(.footnote)
                    .foregroundStyle(.orange)
            }
            HStack(spacing: 10) {
                Button(action: onDecline) {
                    Text(AppLocalization.string("Not now"))
                }
                .buttonStyle(.bordered)
                Button(action: take) {
                    Label(
                        isStreaming ? AppLocalization.string("Snap & send", table: .voice) : AppLocalization.string("Take a photo", table: .voice),
                        systemImage: "camera.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
            }
            .disabled(isSending)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .conduitGlassControl(cornerRadius: 18, interactive: false)
        .accessibilityIdentifier("voice.localLive.photoRequest")
        .onAppear {
            UIAccessibility.post(notification: .announcement, argument: "\(Self.title): \(request.reason)")
        }
        .fullScreenCover(isPresented: $showsCamera) {
            CameraCapture { image in
                guard let target else { return }
                Task { await appState.answerLocalLivePhotoRequest(request, with: image, for: target) }
            }
            .ignoresSafeArea()
        }
    }

    private func take() {
        let target = appState.voicePhotoTarget
        // Two cameras can't run at once: live video's own frame is the picture.
        if isStreaming {
            guard let image = snap() else { return }
            Task { await appState.answerLocalLivePhotoRequest(request, with: image, for: target) }
        } else {
            self.target = target
            showsCamera = true
        }
    }
}
