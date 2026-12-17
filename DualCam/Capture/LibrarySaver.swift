import AVFoundation
import Photos
import UIKit

/// Saves the two recordings to the camera roll in one go.
enum LibrarySaver {
    enum SaveError: LocalizedError {
        case notAllowed
        var errorDescription: String? { "DualCam isn't allowed to add videos to Photos. Turn it on in Settings › DualCam › Photos." }
    }

    static func save(_ urls: [URL]) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw SaveError.notAllowed
        }
        try await PHPhotoLibrary.shared().performChanges {
            for url in urls {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = true
                request.addResource(with: .video, fileURL: url, options: options)
            }
        }
    }

    /// First frame of a recording, upright, for the thumbnail button.
    static func thumbnail(for url: URL) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        guard let result = try? await generator.image(at: .zero) else { return nil }
        return UIImage(cgImage: result.image)
    }
}
