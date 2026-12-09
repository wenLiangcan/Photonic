import CoreGraphics
import Foundation
import ImageIO
import os

actor WaterfallImageLoader {
    static let shared = WaterfallImageLoader()

    private let thumbnailCache = ThumbnailCache()
    private var aspectRatioCache: [String: CGFloat] = [:]
    private let decoders = (0..<4).map { _ in ThumbnailDecoder() }

    private let headerReaders = (0..<4).map { _ in NetworkPreviewReader() }
    private let suppliedDiskCache: NetworkThumbnailDiskCache?
    private let preferHDRProvider: @Sendable () -> Bool
    private nonisolated var diskCache: NetworkThumbnailDiskCache { suppliedDiskCache ?? .shared }

    init(
        diskCache: NetworkThumbnailDiskCache? = nil,
        preferHDR: @escaping @Sendable () -> Bool = { HDRDisplaySettings.isSharedEffectivelyEnabled }
    ) {
        suppliedDiskCache = diskCache
        preferHDRProvider = preferHDR
    }

    nonisolated var memoryUsageBytes: Int {
        thumbnailCache.memoryUsageBytes
    }

    nonisolated func clearThumbnailCache() {
        thumbnailCache.clear()
    }

    func clearMemory() async {
        thumbnailCache.clear()
        aspectRatioCache.removeAll(keepingCapacity: false)
        for reader in headerReaders {
            await reader.clearSources()
        }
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
        let generation = thumbnailCache.currentGeneration
        let preview = await headerReader(for: item).preview(for: item, size: size, key: key,
                                                            diskCache: item.thumbnailVersion == nil ? nil : diskCache)
        guard !Task.isCancelled else { return nil }
        if let preview {
            thumbnailCache.insert(preview.image, for: preview.isFinal ? key : previewKey, ifGeneration: generation)
        }
        return preview
    }

    nonisolated static func thumbnailPixelSize(_ size: Int) -> Int {
        max(128, Int(ceil(Double(size) / 128)) * 128)
    }

    nonisolated func thumbnail(for item: ViewerItem, maxPixelSize: Int) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let preferHDR = preferHDRProvider()
        let size = Self.thumbnailPixelSize(maxPixelSize)
        let key = "\(item.thumbnailKey)#\(size)"
        if let cached = thumbnailCache.image(for: key) { return cached }

        // Equal requests use the same serial decoder, so concurrent misses decode once.
        let index = Int(key.hashValue.magnitude % UInt(decoders.count))
        return await decoders[index].thumbnail(for: item.url, size: size, key: key,
                                               preferHDR: preferHDR, cache: thumbnailCache,
                                               diskCache: item.thumbnailVersion == nil ? nil : diskCache)
    }

    nonisolated private static func readAspectRatio(from url: URL) -> CGFloat? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(
                url as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ) else { return nil }
            return aspectRatio(of: source)
        }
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

// Strict byte-budgeted LRU cache guarded by a lock; CGImage values are immutable.
private final class ThumbnailCache: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private let storage = MemoryBudgetCache<String, CGImage>(maxBytes: 64 * 1024 * 1024, maxCount: 120)
    private var generation: UInt64 = 0
    private let memoryPressureSource: DispatchSourceMemoryPressure

    init() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        self.memoryPressureSource = source
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let isCritical = source.data.contains(.critical)
            self.lock.withLock {
                if isCritical {
                    self.storage.removeAll()
                } else {
                    self.storage.trim(toBytes: self.storage.maxBytes / 2)
                }
            }
        }
        source.resume()
    }

    deinit {
        memoryPressureSource.cancel()
    }

    var currentGeneration: UInt64 {
        lock.withLock { generation }
    }

    var memoryUsageBytes: Int {
        lock.withLock { storage.totalBytes }
    }

    func image(for key: String) -> CGImage? {
        lock.withLock { storage.value(forKey: key) }
    }

    func insert(_ image: CGImage, for key: String, ifGeneration expectedGeneration: UInt64? = nil) {
        let cost = max(1, image.bytesPerRow * image.height)
        lock.withLock {
            if let expectedGeneration, generation != expectedGeneration { return }
            storage.insert(image, forKey: key, cost: cost)
        }
    }

    func clear() {
        lock.withLock {
            generation &+= 1
            storage.removeAll()
        }
    }
}

private actor ThumbnailDecoder {
    func thumbnail(for url: URL, size: Int, key: String, preferHDR: Bool, cache: ThumbnailCache,
                   diskCache: NetworkThumbnailDiskCache?) -> CGImage? {
        let generation = cache.currentGeneration
        guard !Task.isCancelled else { return nil }
        if let cached = cache.image(for: key) { return cached }
        if let saved = diskCache?.image(for: key) {
            guard !Task.isCancelled else { return nil }
            cache.insert(saved, for: key, ifGeneration: generation)
            return saved
        }
        guard let image = Self.makeThumbnail(from: url, maxPixelSize: size, preferHDR: preferHDR) else { return nil }
        guard !Task.isCancelled else { return nil }
        cache.insert(image, for: key, ifGeneration: generation)
        if !PhotoLoader.isHDRImage(image) {
            diskCache?.insert(image, for: key)
        }
        return image
    }

    private static func makeThumbnail(from url: URL, maxPixelSize: Int, preferHDR: Bool) -> CGImage? {
        autoreleasepool {
            guard !Task.isCancelled,
                  let source = CGImageSourceCreateWithURL(url as CFURL, [
                    kCGImageSourceShouldCache: false
                  ] as CFDictionary) else { return nil }

            if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = properties[kCGImagePropertyPixelWidth] as? Int,
               let height = properties[kCGImagePropertyPixelHeight] as? Int,
               width > 0, height > 0 {
                let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
                let targetMax = min(max(width, height), maxPixelSize)
                if let image = PhotoLoader.decodeScaledBitmap(
                    from: source,
                    rawWidth: width,
                    rawHeight: height,
                    orientation: orientation,
                    maxPixelSize: targetMax,
                    preferHDR: preferHDR,
                    isCancelled: { Task.isCancelled }
                ) {
                    return image
                }
            }

            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceDecodeRequest: preferHDR ? kCGImageSourceDecodeToHDR : kCGImageSourceDecodeToSDR
            ]
            guard !Task.isCancelled else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
    }
}
