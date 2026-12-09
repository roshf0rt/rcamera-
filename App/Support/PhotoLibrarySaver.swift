import Photos
#if RWATER
import ImageIO
#endif

enum PhotoLibrarySaver {
    enum SaveError: LocalizedError {
        case denied

        var errorDescription: String? { "Photo library access is off. Allow it in Settings to save captures." }
    }

    static func requestAccess() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        return status == .authorized || status == .limited
    }

    static func savePhoto(heicURL: URL, rawURL: URL?) async throws {
        guard await requestAccess() else { throw SaveError.denied }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, fileURL: heicURL, options: nil)
            if let rawURL {
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                request.addResource(with: .alternatePhoto, fileURL: rawURL, options: options)
            }
        }
    }

    static func saveVideo(url: URL) async throws {
        guard await requestAccess() else { throw SaveError.denied }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .video, fileURL: url, options: nil)
        }
    }

    #if RWATER
    static func saveProxy(_ data: Data) async throws -> String? {
        guard await requestAccess() else { throw SaveError.denied }
        var identifier: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photoProxy, data: data, options: nil)
            identifier = request.placeholderForCreatedAsset?.localIdentifier
        }
        return identifier
    }

    static func originalPhoto(id: String) async -> Data? {
        let access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard access == .authorized || access == .limited,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        let options = PHImageRequestOptions()
        options.version = .original
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        let data: Data? = await withCheckedContinuation { continuation in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                if (info?[PHImageResultIsDegradedKey] as? Bool) != true { continuation.resume(returning: data) }
            }
        }
        guard let data,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              max(width, height) >= 5712, min(width, height) >= 4284 else { return nil }
        return data
    }
    #endif
}
