import CryptoKit
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

/// Read JPEG headers separately from full-image decodes so a slow original
/// cannot hold up previews. ImageIO interprets both EXIF and its orientation.
actor NetworkPreviewReader {
    private let sources = NSCache<NSString, CGImageSource>()

    init() {
        // Bound cached incremental CGImageSources tightly because Lightroom
        // JPEGs carry large XMP tag trees (~200–400 KB parsed per source).
        sources.countLimit = 6
        sources.totalCostLimit = 1024 * 1024
    }

    func clearSources() {
        sources.removeAllObjects()
    }

    func aspectRatio(for item: ViewerItem) -> CGFloat? {
        autoreleasepool {
            source(for: item).flatMap(WaterfallImageLoader.aspectRatio)
        }
    }

    func preview(for item: ViewerItem, size: Int, key: String,
                 diskCache: NetworkThumbnailDiskCache?) -> WaterfallImageLoader.Preview? {
        guard !Task.isCancelled else { return nil }
        if let saved = diskCache?.image(for: key) {
            return .init(image: saved, isFinal: true)
        }
        return autoreleasepool {
            guard item.isNetworkJPEG, let source = source(for: item), !Task.isCancelled else { return nil }
            // ImageIO can synthesize a thumbnail when these keys are omitted.
            // A partial source must only be used to decode an existing preview.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: false,
                kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceThumbnailMaxPixelSize: size
            ]
            guard let raw = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let image = PhotoLoader.materializeMappedBitmap(raw, isCancelled: { Task.isCancelled }),
                  let ratio = WaterfallImageLoader.aspectRatio(of: source),
                  abs(CGFloat(image.width) - CGFloat(image.height) * ratio) <= max(2, ratio) else { return nil }
            let isFinal = max(image.width, image.height) >= size
            if isFinal { diskCache?.insert(image, for: key) }
            return .init(image: image, isFinal: isFinal)
        }
    }

    private func source(for item: ViewerItem) -> CGImageSource? {
        guard !Task.isCancelled else { return nil }
        let key = item.thumbnailKey as NSString
        if let cached = sources.object(forKey: key) { return cached }

        let source = CGImageSourceCreateIncremental([kCGImageSourceShouldCache: false] as CFDictionary)
        for length in [64 * 1024, 256 * 1024] {
            guard !Task.isCancelled,
                  let header = PhotoLoader.readMappedPrefix(from: item.url, maxBytes: length, isCancelled: { Task.isCancelled }) else {
                break
            }
            CGImageSourceUpdateData(source, header as CFData, header.count < length)
            if WaterfallImageLoader.aspectRatio(of: source) != nil {
                sources.setObject(source, forKey: key, cost: header.count)
                return source
            }
            if header.count < length { break }
        }
        return nil
    }
}

/// A bounded, local URLCache for finished network thumbnails. Requests are
/// dictionary keys only. No URLSession or HTTP connection is involved.
final class NetworkThumbnailDiskCache: Sendable {
    static let shared = NetworkThumbnailDiskCache()
    static let defaultLimitMiB = 256
    static let bytesPerMiB = 1024 * 1024
    static let limitRange = 0...(Int.max / bytesPerMiB)
    private static let limitKey = "WaterfallDiskCacheLimitMiB"

    private struct Policy {
        var limitMiB: Int
        var generation: UInt64 = 0
    }

    private let cache: URLCache?
    private let policy: OSAllocatedUnfairLock<Policy>

    init(storage: URLCache) {
        cache = storage
        policy = OSAllocatedUnfairLock(initialState: Policy(limitMiB: Self.defaultLimitMiB))
    }

    init(directory: URL? = nil, defaults: UserDefaults = .standard) {
        let saved = defaults.object(forKey: Self.limitKey) as? Int
        let limit = saved.flatMap { Self.limitRange.contains($0) ? $0 : nil } ?? Self.defaultLimitMiB
        policy = OSAllocatedUnfairLock(initialState: Policy(limitMiB: limit))
        let base = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        if let base, (try? base.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true {
            cache = URLCache(memoryCapacity: 0, diskCapacity: limit * Self.bytesPerMiB,
                             directory: base.appendingPathComponent("Photonic/WaterfallThumbnails", isDirectory: true))
        } else {
            cache = nil
        }
    }

    var limitMiB: Int { policy.withLock { $0.limitMiB } }
    var diskUsage: Int { cache?.currentDiskUsage ?? 0 }

    @MainActor func setLimitMiB(_ limit: Int, defaults: UserDefaults = .standard) {
        guard Self.limitRange.contains(limit), limit != limitMiB else { return }
        defaults.set(limit, forKey: Self.limitKey)
        policy.withLock { policy in
            let capacity = limit * Self.bytesPerMiB
            let shrinking = limit < policy.limitMiB
            policy.limitMiB = limit
            policy.generation &+= 1
            cache?.diskCapacity = capacity
            // URLCache applies a lower capacity to future writes. An existing
            // over-budget store can otherwise survive indefinitely.
            if limit == 0 || (shrinking && diskUsage > capacity) {
                cache?.removeAllCachedResponses()
            }
        }
    }

    func clear() {
        policy.withLock {
            $0.generation &+= 1
            cache?.removeAllCachedResponses()
        }
    }

    private var writeGeneration: UInt64? {
        policy.withLock { $0.limitMiB > 0 ? $0.generation : nil }
    }

    func ratios(for key: String, count: Int) -> [CGFloat]? {
        guard limitMiB > 0, let data = cache?.cachedResponse(for: request(for: key))?.data,
              let ratios = try? PropertyListDecoder().decode([CGFloat].self, from: data),
              ratios.count == count, ratios.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        return ratios
    }

    func insert(_ ratios: [CGFloat], for key: String) {
        guard let generation = writeGeneration, let data = try? PropertyListEncoder().encode(ratios) else { return }
        store(data, type: "application/octet-stream", key: key, generation: generation)
    }

    func image(for key: String) -> CGImage? {
        autoreleasepool {
            guard limitMiB > 0, let data = cache?.cachedResponse(for: request(for: key))?.data,
                  let source = CGImageSourceCreateWithData(
                    data as CFData,
                    [kCGImageSourceShouldCache: false] as CFDictionary
                  ),
                  let raw = CGImageSourceCreateImageAtIndex(
                    source,
                    0,
                    [
                        kCGImageSourceShouldCache: false,
                        kCGImageSourceShouldCacheImmediately: false
                    ] as CFDictionary
                  ) else { return nil }
            return PhotoLoader.materializeMappedBitmap(raw)
        }
    }

    func insert(_ image: CGImage, for key: String) {
        autoreleasepool {
            guard cache != nil, let generation = writeGeneration else { return }
            let opaque = PhotoLoader.isOpaque(image)
            let uti = (opaque ? UTType.jpeg : UTType.png).identifier as CFString
            let mimeType = opaque ? "image/jpeg" : "image/png"
            let options: CFDictionary? = opaque
                ? [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary
                : nil
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, uti, 1, nil) else { return }
            CGImageDestinationAddImage(destination, image, options)
            guard CGImageDestinationFinalize(destination) else { return }
            store(data as Data, type: mimeType, key: key, generation: generation)
        }
    }

    private func store(_ data: Data, type: String, key: String, generation: UInt64) {
        guard let cache else { return }
        let request = request(for: key)
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Cache-Control": "max-age=31536000", "Content-Type": type]) else { return }
        policy.withLock {
            guard $0.generation == generation, data.count <= $0.limitMiB * Self.bytesPerMiB else { return }
            cache.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
        }
    }

    private func request(for key: String) -> URLRequest {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return URLRequest(url: URL(string: "https://photonic.invalid/waterfall/v1/\(digest)")!)
    }
}
