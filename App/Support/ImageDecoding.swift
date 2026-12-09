import ImageIO
import UIKit

/// Decodes pictures off the main thread at the size they are shown at.
///
/// `UIImage(contentsOfFile:)` only reads the file: the picture is decoded the first time it is drawn, which is on
/// the main thread, so every new thumbnail or photo page cost a frame or more while scrolling or swiping. ImageIO
/// here decodes right away (`ShouldCacheImmediately`), already scaled down, and turned by the file's orientation.
enum ImageDecoding {
    /// Long side of the photos the viewer shows. A 12 MP photo stays whole; a 48 MP one is shown at a quarter of
    /// its pixels (a quarter of the memory), still more than the screen at the deepest zoom of most photos.
    static let viewerPixels = 4032

    /// Long side of grid thumbnails: three to a row at the phone's pixel density.
    static let thumbnailPixels = 600

    #if RWATER
    private static let thumbnails: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()
    #endif

    /// The picture at `url`, decoded, its long side at most `maxPixels`.
    static func image(at url: URL, maxPixels: Int) -> UIImage? {
        #if RWATER
        let key: NSString?
        if maxPixels <= thumbnailPixels,
           let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            key = "\(url.path)|\(maxPixels)|\(modified.timeIntervalSinceReferenceDate)" as NSString
        } else {
            key = nil
        }
        if let key, let cached = thumbnails.object(forKey: key) { return cached }
        #endif
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = UIImage(cgImage: cgImage)
        #if RWATER
        if let key { thumbnails.setObject(image, forKey: key, cost: cgImage.bytesPerRow * cgImage.height) }
        #endif
        return image
    }

    /// The long side of the picture at `url` in pixels, read from its header without decoding it.
    static func pixelLongSide(at url: URL) -> Int? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return max(width, height)
    }
}
