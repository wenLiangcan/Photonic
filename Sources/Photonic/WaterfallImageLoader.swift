import CoreGraphics
import Foundation
import ImageIO

actor WaterfallImageLoader {
    static let shared = WaterfallImageLoader()

    private let thumbnailCache = ThumbnailCache()
    private var aspectRatioCache: [String: CGFloat] = [:]
    private let decoders = (0..<4).map { _ in ThumbnailDecoder() }

    private let headerReaders = (0..<4).map { _ in NetworkPreviewReader() }
    private let suppliedDiskCache: NetworkThumbnailDiskCache?
    private nonisolated var diskCache: NetworkThumbnailDiskCache { suppliedDiskCache ?? .shared }

    init(diskCache: NetworkThumbnailDiskCache? = nil) {
        suppliedDiskCache = diskCache
    }

    func aspectRatios(for items: [ViewerItem]) async -> [String: CGFloat] {
        // The ordered fingerprint invalidates the saved layout on edits, replacements or reordering.
        let versions = items.compactMap(\.thumbnailVersion)
        let layoutKey = !versions.isEmpty && versions.count == items.count
            ? "layout\u{0}" + versions.joined(separator: "\u{0}") : nil
        if let layoutKey, let ratios = diskCache.ratios(for: layoutKey, count: items.count) {
            return Dictionary(zip(items.map(\.id), ratios), uniquingKeysWith: { first, _ in first })
        }

        var result: [String: CGFloat] = [:]
        result.reserveCapacity(items.count)
        for item in items {
            guard !Task.isCancelled else { break }
            let key = item.thumbnailKey
            if let cached = aspectRatioCache[key] {
                result[item.id] = cached
            } else {
                let fromHeader = item.isNetworkJPEG ? await headerReader(for: item).aspectRatio(for: item) : nil
                guard !Task.isCancelled else { break }
                let ratio = fromHeader ?? Self.readAspectRatio(from: item.url)
                if let ratio { aspectRatioCache[key] = ratio }
                result[item.id] = ratio ?? 4 / 3
            }
        }
        if let layoutKey, !Task.isCancelled {
            let ratios = items.compactMap { aspectRatioCache[$0.thumbnailKey] }
            if ratios.count == items.count { diskCache.insert(ratios, for: layoutKey) }
        }
        return result
    }

    nonisolated private func headerReader(for item: ViewerItem) -> NetworkPreviewReader {
        headerReaders[Int(item.id.hashValue.magnitude % UInt(headerReaders.count))]
    }

    struct Preview {
        let image: CGImage
        let isFinal: Bool
    }

    nonisolated func networkPreview(for item: ViewerItem, maxPixelSize: Int) async -> Preview? {
        let size = Self.thumbnailPixelSize(maxPixelSize)
        let key = "\(item.thumbnailKey)#\(size)"
        guard !Task.isCancelled else { return nil }
        if let cached = thumbnailCache.image(for: key) { return Preview(image: cached, isFinal: true) }
        let previewKey = key + "#preview"
        if let cached = thumbnailCache.image(for: previewKey) { return Preview(image: cached, isFinal: false) }
        let preview = await headerReader(for: item).preview(for: item, size: size, key: key,
                                                            diskCache: item.thumbnailVersion == nil ? nil : diskCache)
        if let preview { thumbnailCache.insert(preview.image, for: preview.isFinal ? key : previewKey) }
        return preview
    }

    nonisolated static func thumbnailPixelSize(_ size: Int) -> Int {
        max(128, Int(ceil(Double(size) / 128)) * 128)
    }

    nonisolated func thumbnail(for item: ViewerItem, maxPixelSize: Int) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let size = Self.thumbnailPixelSize(maxPixelSize)
        let key = "\(item.thumbnailKey)#\(size)"
        if let cached = thumbnailCache.image(for: key) { return cached }

        // Equal requests use the same serial decoder, so concurrent misses decode once.
        let index = Int(key.hashValue.magnitude % UInt(decoders.count))
        return await decoders[index].thumbnail(for: item.url, size: size, key: key, cache: thumbnailCache,
                                               diskCache: item.thumbnailVersion == nil ? nil : diskCache)
    }

    nonisolated private static func readAspectRatio(from url: URL) -> CGFloat? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return aspectRatio(of: source)
    }

    nonisolated static func aspectRatio(of source: CGImageSource) -> CGFloat? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0 else { return nil }

        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if (5...8).contains(orientation) {
            return CGFloat(height.doubleValue / width.doubleValue)
        }
        return CGFloat(width.doubleValue / height.doubleValue)
    }
}

// NSCache supports concurrent lookups and insertions. Its CGImage values are immutable.
private final class ThumbnailCache: @unchecked Sendable {
    private let cache = NSCache<NSString, CGImage>()

    init() {
        cache.countLimit = 240
        cache.totalCostLimit = 160 * 1024 * 1024
    }

    func image(for key: String) -> CGImage? {
        cache.object(forKey: key as NSString)
    }

    func insert(_ image: CGImage, for key: String) {
        cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }
}

private actor ThumbnailDecoder {
    func thumbnail(for url: URL, size: Int, key: String, cache: ThumbnailCache,
                   diskCache: NetworkThumbnailDiskCache?) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let cached = cache.image(for: key) { return cached }
        if let saved = diskCache?.image(for: key) {
            cache.insert(saved, for: key)
            return saved
        }
        guard let image = Self.makeThumbnail(from: url, maxPixelSize: size) else { return nil }
        cache.insert(image, for: key)
        diskCache?.insert(image, for: key)
        return Task.isCancelled ? nil : image
    }

    private static func makeThumbnail(from url: URL, maxPixelSize: Int) -> CGImage? {
        guard !Task.isCancelled,
              let source = CGImageSourceCreateWithURL(url as CFURL, [
                kCGImageSourceShouldCache: false
              ] as CFDictionary) else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard !Task.isCancelled else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
