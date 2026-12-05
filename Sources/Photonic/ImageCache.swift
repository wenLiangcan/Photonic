import AppKit
import CoreGraphics
import ImageIO

struct CachedPhotoPreview {
    let image: NSImage
    let nativePixelSize: CGSize
    let isFullResolution: Bool
    let isOpaque: Bool
}

private final class PreviewCacheBox: NSObject {
    let preview: CachedPhotoPreview

    init(_ preview: CachedPhotoPreview) {
        self.preview = preview
    }
}

@MainActor
final class ImageCache {
    static let shared = ImageCache()

    static let previewMaxPixelSize = 2048

    private let fullCache = NSCache<NSURL, NSImage>()
    private let previewCache = NSCache<NSURL, PreviewCacheBox>()
    private let loader = PhotoLoader()
    private var inFlightFull: [URL: Task<NSImage?, Never>] = [:]
    private var inFlightPreviews: [URL: Task<CachedPhotoPreview?, Never>] = [:]
    private var prefetchTasks: [URL: Task<Void, Never>] = [:]

    private init() {
        fullCache.countLimit = 48
        fullCache.totalCostLimit = 256 * 1024 * 1024
        previewCache.countLimit = 80
        previewCache.totalCostLimit = 180 * 1024 * 1024
    }

    func cachedFullImage(for url: URL) -> NSImage? {
        fullCache.object(forKey: url as NSURL)
    }

    func cachedPreview(for url: URL) -> CachedPhotoPreview? {
        previewCache.object(forKey: url as NSURL)?.preview
    }

    func image(for url: URL) -> NSImage? {
        let key = url as NSURL
        if let cached = fullCache.object(forKey: key) { return cached }
        guard let image = NSImage(contentsOf: url) else { return nil }
        fullCache.setObject(image, forKey: key, cost: approximateCost(image))
        return image
    }

    func loadPreview(for url: URL) async -> CachedPhotoPreview? {
        let key = url as NSURL
        if let cached = previewCache.object(forKey: key) {
            return cached.preview
        }
        if let existing = inFlightPreviews[url] {
            return await existing.value
        }

        let maxPixelSize = Self.previewMaxPixelSize
        let task = Task<CachedPhotoPreview?, Never> {
            guard let frame = await PhotoLoader.preview(url, maxPixelSize: maxPixelSize) else {
                return nil
            }
            let image = NSImage(
                cgImage: frame.image,
                size: NSSize(width: frame.image.width, height: frame.image.height)
            )
            return CachedPhotoPreview(
                image: image,
                nativePixelSize: frame.nativeSize,
                isFullResolution: frame.isFullResolution,
                isOpaque: frame.isOpaque
            )
        }
        inFlightPreviews[url] = task
        let preview = await task.value
        if inFlightPreviews[url] == task {
            inFlightPreviews.removeValue(forKey: url)
        }
        if let preview {
            let cost = preview.image.pixelCost
            previewCache.setObject(PreviewCacheBox(preview), forKey: key, cost: cost)
            if preview.isFullResolution, fullCache.object(forKey: key) == nil {
                fullCache.setObject(preview.image, forKey: key, cost: cost)
            }
        }
        return preview
    }

    func loadImage(for url: URL) async -> NSImage? {
        let key = url as NSURL
        if let cached = fullCache.object(forKey: key) { return cached }
        if let cachedPreview = previewCache.object(forKey: key)?.preview,
           cachedPreview.isFullResolution {
            fullCache.setObject(cachedPreview.image, forKey: key, cost: cachedPreview.image.pixelCost)
            return cachedPreview.image
        }
        if let existing = inFlightFull[url] {
            return await existing.value
        }

        let loader = self.loader
        let task = Task<NSImage?, Never> {
            await loader.load(url)
        }
        inFlightFull[url] = task
        let image = await task.value
        if inFlightFull[url] == task {
            inFlightFull.removeValue(forKey: url)
        }
        if let image {
            fullCache.setObject(image, forKey: key, cost: approximateCost(image))
        }
        return image
    }

    /// Pre-decodes screen-sized previews for adjacent photos so rapid slides
    /// and trackpad peeks hit RAM synchronously on frame zero.
    func prefetchPreviews(for urls: [URL]) {
        let desired = Set(urls)
        for (url, task) in prefetchTasks where !desired.contains(url) {
            task.cancel()
            prefetchTasks.removeValue(forKey: url)
        }

        for url in urls {
            guard previewCache.object(forKey: url as NSURL) == nil,
                  fullCache.object(forKey: url as NSURL) == nil,
                  prefetchTasks[url] == nil else { continue }
            prefetchTasks[url] = Task(priority: .utility) { [weak self] in
                guard let self else { return }
                _ = await self.loadPreview(for: url)
                self.prefetchTasks.removeValue(forKey: url)
            }
        }
    }

    func cancelPrefetches() {
        prefetchTasks.values.forEach { $0.cancel() }
        prefetchTasks.removeAll()
    }

    private func approximateCost(_ image: NSImage) -> Int {
        image.pixelCost
    }
}

private extension NSImage {
    var pixelCost: Int {
        if let rep = representations.max(by: { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }),
           rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return rep.pixelsWide * rep.pixelsHigh * 4
        }
        return max(1, Int(size.width * size.height * 4))
    }
}

// Serialize full-resolution decodes to bound memory during fast navigation.
actor PhotoLoader {
    struct Preview: Sendable {
        let image: CGImage
        let nativeSize: CGSize
        let isFullResolution: Bool
        let isOpaque: Bool
    }

    // Prepare neighboring pages off the main thread, independently of the
    // full-size decoder. Always build from the real image so DSLR/iPhone
    // embedded 160px EXIF thumbnails never flash blurry during slides.
    @concurrent static func preview(_ url: URL, maxPixelSize: Int = 2048) async -> Preview? {
        guard !Task.isCancelled,
              let source = CGImageSourceCreateWithURL(url as CFURL, [
                kCGImageSourceShouldCache: false
              ] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              !Task.isCancelled else { return nil }

        let frameCount = CGImageSourceGetCount(source)
        let rotated = (5...8).contains(info[kCGImagePropertyOrientation] as? Int ?? 1)
        let nativeSize = CGSize(width: rotated ? height : width, height: rotated ? width : height)
        let longestEdge = max(width, height)
        let targetMax = min(maxPixelSize, longestEdge)

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: targetMax,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              !Task.isCancelled else { return nil }

        let isFullResolution = frameCount == 1
            && image.width >= Int(nativeSize.width)
            && image.height >= Int(nativeSize.height)
        return Preview(
            image: image,
            nativeSize: nativeSize,
            isFullResolution: isFullResolution,
            isOpaque: Self.isOpaque(image)
        )
    }

    func load(_ url: URL) -> sending NSImage? {
        guard !Task.isCancelled else { return nil }
        // Keep AppKit's representation handling for multi-frame images.
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [
            kCGImageSourceShouldCache: false
        ] as CFDictionary),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            return NSImage(contentsOf: url)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard !Task.isCancelled else { return nil }
        guard let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return NSImage(contentsOf: url)
        }
        return NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
    }

    static func isOpaque(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            true
        default:
            false
        }
    }
}
