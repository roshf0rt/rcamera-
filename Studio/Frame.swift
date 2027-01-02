import PhotosUI
import CryptoKit
import UniformTypeIdentifiers
import ImageIO

struct RollItem: Identifiable {
    let url: URL
    let sidecar: URL
    var id: String {url.lastPathComponent}
    var isRAW: Bool {url.pathExtension == "dng"}

    static func resource(_ asset: PHAsset) -> PHAssetResource? {
        let all = PHAssetResource.assetResources(for:asset).filter {
            [.alternatePhoto,.photo,.fullSizePhoto].contains($0.type)
        }
        return all.first { $0.originalFilename.lowercased().hasSuffix(".dng") || $0.uniformTypeIdentifier == "com.adobe.raw-image" }
            ?? all.first {$0.type == .photo} ?? all.first
    }

    static func fetch(_ resource: PHAssetResource) async throws -> RollItem {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? fm.removeItem(at:temp)}
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (reply:CheckedContinuation<Void,Error>) in
            PHAssetResourceManager.default().writeData(for:resource,toFile:temp,options:options) { error in
                if let error {reply.resume(throwing:error)} else {reply.resume()}
            }
        }
        return try read(temp)
    }
    static func fetch(_ selection: PHPickerResult) async throws -> RollItem {
        if let identifier = selection.assetIdentifier,
           [.authorized,.limited].contains(PHPhotoLibrary.authorizationStatus(for:.readWrite)),
           let asset = PHAsset.fetchAssets(withLocalIdentifiers:[identifier],options:nil).firstObject,
           let photo = resource(asset) {return try await fetch(photo)}
        let provider = selection.itemProvider
        let type = provider.registeredTypeIdentifiers.first {UTType($0)?.conforms(to:.rawImage) == true} ?? UTType.image.identifier
        return try await withCheckedThrowingContinuation { reply in
            provider.loadFileRepresentation(forTypeIdentifier:type) { url,error in
                guard let url else {reply.resume(throwing:error ?? RenderError.invalid);return}
                reply.resume(with:Result {try read(url)})
            }
        }
    }

    private static func read(_ original: URL) throws -> RollItem {
        let fm = FileManager.default
        guard let source = CGImageSourceCreateWithURL(original as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,
              let props = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [String:Any] else {throw RenderError.invalid}
        let raw = type == "com.adobe.raw-image" || props[kCGImagePropertyDNGDictionary as String] != nil
        let suffix = raw ? "dng" : (UTType(type)?.preferredFilenameExtension ?? "jpg")
        let folder = try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
            .appendingPathComponent("YCGrade",isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        let file = try FileHandle(forReadingFrom:original)
        defer {try? file.close()}
        var hash = SHA256()
        while let chunk = try file.read(upToCount:1024*1024),!chunk.isEmpty {hash.update(data:chunk)}
        let key = hash.finalize().prefix(16).map {String(format:"%02x",$0)}.joined()
        let url = fm.temporaryDirectory.appendingPathComponent("YC-"+UUID().uuidString+"."+suffix)
        try fm.copyItem(at:original,to:url)
        return RollItem(url:url,sidecar:folder.appendingPathComponent(key+".json"))
    }
}
