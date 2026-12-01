//
//  CameraCapture.swift
//  Conduit
//
//  The system camera for the composer's Camera item: take a photo, or in a
//  chat or room composer record a video, and attach it without leaving the
//  chat or saving it to the photo library. PhotosPicker can't host a
//  camera, so this wraps UIImagePickerController.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct CameraCapture: UIViewControllerRepresentable {
    /// Whether this device has a camera (the simulator doesn't).
    static var isAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }

    let onCapture: (UIImage) -> Void
    /// Set by a composer that takes videos: the camera offers Video beside
    /// Photo, and a recording arrives as a file already moved into the
    /// staging folder (the picker's own copy is temporary), or nil when it
    /// couldn't be kept.
    var onVideo: ((URL?) -> Void)?
    /// The longest recording the camera allows (see ComposerVideoCapture).
    var videoMaximumDuration: TimeInterval = ComposerVideoCapture.longestRecording
    @Environment(\.dismiss) private var dismiss

    /// Photos only: a voice screen's picture, a profile picture.
    init(onCapture: @escaping (UIImage) -> Void) {
        self.onCapture = onCapture
    }

    /// Photos and videos, for a composer: the system camera's own
    /// Photo/Video switch, so the attach menu keeps its one Camera item.
    init(
        videoLimitMegabytes: Int,
        onPhoto: @escaping (UIImage) -> Void,
        onVideo: @escaping (URL?) -> Void
    ) {
        self.onCapture = onPhoto
        self.onVideo = onVideo
        self.videoMaximumDuration = ComposerVideoCapture.maximumDuration(limitMegabytes: videoLimitMegabytes)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        if onVideo != nil,
           UIImagePickerController.availableMediaTypes(for: .camera)?.contains(UTType.movie.identifier) == true {
            picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
            picker.videoQuality = ComposerVideoCapture.recordingQuality
            picker.videoMaximumDuration = videoMaximumDuration
        } else {
            picker.mediaTypes = [UTType.image.identifier]
        }
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var parent: CameraCapture
        init(_ parent: CameraCapture) { self.parent = parent }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let movie = info[.mediaURL] as? URL, let onVideo = parent.onVideo {
                // Moved now, while the picker's file is certainly there; a
                // move within the app's temporary folder is a rename.
                onVideo(ComposerVideoCapture.takeRecording(at: movie))
            } else if let image = info[.originalImage] as? UIImage {
                parent.onCapture(image)
            }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}
