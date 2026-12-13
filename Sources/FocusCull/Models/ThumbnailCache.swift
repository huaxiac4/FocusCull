import AppKit
import FocusCullCore
import Foundation
import ImageIO

// MARK: - 基于 NSCache 的异步缩略图与高清预览缓存

public final class ThumbnailCache: @unchecked Sendable {
    public static let shared = ThumbnailCache()

    private let thumbCache = NSCache<NSString, NSImage>()
    private let previewCache = NSCache<NSString, NSImage>()
    private let queue = DispatchQueue(label: "com.lee.focuscull.thumbnail-loader", qos: .userInitiated, attributes: .concurrent)

    private init() {
        thumbCache.countLimit = 1200
        thumbCache.totalCostLimit = 280 * 1024 * 1024 // ~280MB

        previewCache.countLimit = 16
        previewCache.totalCostLimit = 260 * 1024 * 1024
    }

    public func clearAll() {
        thumbCache.removeAllObjects()
        previewCache.removeAllObjects()
    }

    public func cachedThumbnail(for url: URL, maxPixel: Int) -> NSImage? {
        let key = "\(url.standardizedFileURL.path)#\(maxPixel)" as NSString
        return thumbCache.object(forKey: key)
    }

    public func loadThumbnail(for url: URL, maxPixel: Int = 560) async -> NSImage? {
        let standardized = url.standardizedFileURL
        let keyStr = "\(standardized.path)#\(maxPixel)"
        if let hit = thumbCache.object(forKey: keyStr as NSString) {
            return hit
        }

        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                let nsKey = keyStr as NSString
                if let hit = self.thumbCache.object(forKey: nsKey) {
                    continuation.resume(returning: hit)
                    return
                }
                guard let image = Self.decodeNSImage(url: standardized, maxPixel: maxPixel, preferEmbeddedForRaw: true) else {
                    continuation.resume(returning: nil)
                    return
                }
                let cost = Int(image.size.width * image.size.height * 4)
                self.thumbCache.setObject(image, forKey: nsKey, cost: max(1, cost))
                continuation.resume(returning: image)
            }
        }
    }

    public func loadFullPreview(for url: URL, maxPixel: Int = 2600) async -> NSImage? {
        let standardized = url.standardizedFileURL
        let keyStr = "\(standardized.path)#preview#\(maxPixel)"
        if let hit = previewCache.object(forKey: keyStr as NSString) {
            return hit
        }

        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                guard let image = Self.decodeNSImage(url: standardized, maxPixel: maxPixel, preferEmbeddedForRaw: false) else {
                    continuation.resume(returning: nil)
                    return
                }
                let cost = Int(image.size.width * image.size.height * 4)
                self.previewCache.setObject(image, forKey: keyStr as NSString, cost: max(1, cost))
                continuation.resume(returning: image)
            }
        }
    }

    private static func decodeNSImage(url: URL, maxPixel: Int, preferEmbeddedForRaw: Bool) -> NSImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }

        var cgImage: CGImage?
        if preferEmbeddedForRaw && PhotoScanner.isRAW(url) {
            let embeddedOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true
            ]
            if let candidate = CGImageSourceCreateThumbnailAtIndex(source, 0, embeddedOpts as CFDictionary),
               max(candidate.width, candidate.height) >= min(maxPixel / 2, 320) {
                cgImage = candidate
            }
        }

        if cgImage == nil {
            let fullOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, fullOpts as CFDictionary)
        }

        if cgImage == nil {
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }

        guard let finalCG = cgImage else { return nil }
        return NSImage(cgImage: finalCG, size: NSSize(width: finalCG.width, height: finalCG.height))
    }
}
