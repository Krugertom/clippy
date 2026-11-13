import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Off-main image work. Everything goes through ImageIO so full-size bitmaps
/// are only ever decoded transiently (and never on the main thread).
enum ImagePipeline {
    struct Stored: Sendable {
        var imageName: String
        var thumbName: String?
        var pixelWidth: Int
        var pixelHeight: Int
    }

    static let thumbMaxPixels = 640

    /// Validates `data` as an image, writes the PNG payload + JPEG thumbnail.
    /// PNG input is stored byte-for-byte (no decode/re-encode round trip).
    static func store(data: Data, isPNG: Bool, id: UUID, imagesURL: URL, thumbsURL: URL) -> Stored? {
        autoreleasepool {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, options),
                  CGImageSourceGetCount(source) > 0,
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
                  let width = props[kCGImagePropertyPixelWidth] as? Int,
                  let height = props[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0 else { return nil }

            let imageName = "\(id.uuidString).png"
            let imageURL = imagesURL.appendingPathComponent(imageName)
            if isPNG {
                guard (try? data.write(to: imageURL, options: .atomic)) != nil else { return nil }
            } else {
                guard let dest = CGImageDestinationCreateWithURL(
                    imageURL as CFURL, UTType.png.identifier as CFString, 1, nil) else { return nil }
                CGImageDestinationAddImageFromSource(dest, source, 0, nil)
                guard CGImageDestinationFinalize(dest) else {
                    try? FileManager.default.removeItem(at: imageURL)
                    return nil
                }
            }

            var thumbName: String?
            let thumbOptions = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: thumbMaxPixels,
                kCGImageSourceShouldCache: false,
            ] as CFDictionary
            if let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions) {
                let name = "\(id.uuidString).jpg"
                let url = thumbsURL.appendingPathComponent(name)
                if let dest = CGImageDestinationCreateWithURL(
                    url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                    let destProps = [
                        kCGImageDestinationLossyCompressionQuality: 0.82,
                        // Flatten transparency onto neutral gray instead of black.
                        kCGImageDestinationBackgroundColor: CGColor(gray: 0.5, alpha: 1),
                    ] as CFDictionary
                    CGImageDestinationAddImage(dest, thumb, destProps)
                    if CGImageDestinationFinalize(dest) { thumbName = name }
                }
            }
            return Stored(imageName: imageName, thumbName: thumbName, pixelWidth: width, pixelHeight: height)
        }
    }

    /// Decodes an image file straight to display size.
    static func loadThumbnail(at url: URL, maxPixels: Int) -> CGImage? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(
                url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
        }
    }
}

/// Decoded card thumbnails, bounded by bytes (not count) and dropped entirely
/// shortly after the bar closes — an idle Clippy holds no image memory.
@MainActor
enum ThumbnailCache {
    private final class Box { let image: CGImage; init(_ image: CGImage) { self.image = image } }

    private static let cache: NSCache<NSUUID, Box> = {
        let cache = NSCache<NSUUID, Box>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    static func image(for id: UUID) -> CGImage? {
        cache.object(forKey: id as NSUUID)?.image
    }

    static func insert(_ image: CGImage, for id: UUID) {
        cache.setObject(Box(image), forKey: id as NSUUID, cost: image.bytesPerRow * image.height)
    }

    static func remove(_ id: UUID) {
        cache.removeObject(forKey: id as NSUUID)
    }

    static func removeAll() {
        cache.removeAllObjects()
    }
}
