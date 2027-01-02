import Foundation
import Photos
import ImageIO
import UniformTypeIdentifiers
import CryptoKit

enum Album {
    enum Failure: LocalizedError {
        case noData, notDNG, tooLarge
        var errorDescription: String? {
            switch self {
            case .noData: return "Не удалось получить оригинал. Проверьте доступ к снимку в «Фото»."
            case .notDNG: return "Кадр без DNG. Выберите RAW в Godox Camera. JPEG и HEIC не подходят для проявки в yCam."
            case .tooLarge: return "Файл слишком большой для импорта."
            }
        }
    }

    static func resource(in asset: PHAsset) -> PHAssetResource? {
        PHAssetResource.assetResources(for:asset).first {
            [.photo,.alternatePhoto,.fullSizePhoto].contains($0.type) &&
            ($0.originalFilename.lowercased().hasSuffix(".dng") || $0.uniformTypeIdentifier == "com.adobe.raw-image")
        }
    }

    static func recent(from start: Date, until end: Date) -> [PHAssetResource] {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format:"creationDate >= %@ AND creationDate <= %@",start as NSDate,end as NSDate)
        options.sortDescriptors = [NSSortDescriptor(key:"creationDate",ascending:false)]
        options.fetchLimit = 50
        var result: [PHAssetResource] = []
        PHAsset.fetchAssets(with:.image,options:options).enumerateObjects { asset,_,_ in
            if let raw = resource(in:asset) { result.append(raw) }
        }
        return result.reversed()
    }

    static func copy(_ asset: PHAssetResource) async throws -> Bool {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".dng")
        defer {try? FileManager.default.removeItem(at:file)}
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void,Error>) in
            PHAssetResourceManager.default().writeData(for:asset,toFile:file,options:options) { error in
                if let error {reply.resume(throwing:error)} else {reply.resume()}
            }
        }
        return try store(file)
    }

    static func store(_ source: URL) throws -> Bool {
        let fm = FileManager.default
        let size = try source.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard size > 0 else {throw Failure.noData}
        guard size < 512 * 1024 * 1024 else {throw Failure.tooLarge}
        guard let image = CGImageSourceCreateWithURL(source as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary),
              let type = CGImageSourceGetType(image) as String?,
              let properties = CGImageSourceCopyPropertiesAtIndex(image,0,nil) as? [String:Any],
              type == "com.adobe.raw-image" || properties[kCGImagePropertyDNGDictionary as String] != nil else {
            throw Failure.notDNG
        }
        let folder = try fm.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
            .appendingPathComponent("Permanent",isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        let temp = folder.appendingPathComponent(".A2-"+UUID().uuidString+".part")
        defer {try? fm.removeItem(at:temp)}
        try fm.copyItem(at:source,to:temp)
        let file = try FileHandle(forReadingFrom:temp)
        defer {try? file.close()}
        var digest = SHA256()
        while let block = try file.read(upToCount:1024*1024), !block.isEmpty {digest.update(data:block)}
        let suffix = digest.finalize().prefix(12).map {String(format:"%02x",$0)}.joined()
        let dest = folder.appendingPathComponent("A2_"+suffix+".dng")
        if fm.fileExists(atPath:dest.path) {return false}
        try fm.moveItem(at:temp,to:dest)
        return true
    }
}
