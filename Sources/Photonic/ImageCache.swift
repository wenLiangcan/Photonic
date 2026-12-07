import AppKit
import CoreGraphics
import Foundation
import ImageIO

enum DecodedPhoto: @unchecked Sendable {
    case cgImage(CGImage, bitmapBytes: Int)
    case nsImage(NSImage, bitmapBytes: Int)

    var cgImage: CGImage? {
        switch self {
        case .cgImage(let image, _): image
        case .nsImage: nil
        }
    }

    var nsImage: NSImage? {
        switch self {
        case .cgImage: nil
        case .nsImage(let image, _): image
        }
    }

    var bitmapBytes: Int {
        switch self {
        case .cgImage(_, let bytes), .nsImage(_, let bytes): bytes
        }
    }

    var pixelSize: CGSize {
        switch self {
        case .cgImage(let image, _):
            return CGSize(width: image.width, height: image.height)
        case .nsImage(let image, _):
            if let rep = image.representations.max(by: { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }),
               rep.pixelsWide > 0, rep.pixelsHigh > 0 {
                return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
            }
            return image.size
        }
    }

    var longestPixelEdge: Int {
        let size = pixelSize
        return Int(max(size.width, size.height).rounded())
    }

    var isOpaque: Bool {
        switch self {
        case .cgImage(let image, _):
            return PhotoLoader.isOpaque(image)
        case .nsImage(let image, _):
            guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return false
            }
            return PhotoLoader.isOpaque(cgImage)
        }
    }
}

struct CachedPhotoPreview {
    let photo: DecodedPhoto
    let nativePixelSize: CGSize
    let decodedMaxPixelSize: Int
    let isFullResolution: Bool
    let isMultiFrame: Bool
    let isOpaque: Bool

    var bitmapBytes: Int { photo.bitmapBytes }

    func satisfies(maxPixelSize: Int) -> Bool {
        !isMultiFrame && (isFullResolution || decodedMaxPixelSize >= maxPixelSize)
    }
}

struct CachedDetailPhoto {
    let photo: DecodedPhoto
    let nativePixelSize: CGSize
    let decodedMaxPixelSize: Int
    let isFullResolution: Bool
    let isOpaque: Bool

    var bitmapBytes: Int { photo.bitmapBytes }

    func satisfies(maxPixelSize: Int) -> Bool {
        isFullResolution || decodedMaxPixelSize >= maxPixelSize
    }
}

enum PhotoLoadPriority: Comparable, Sendable {
    case low
    case normal
    case high

    var operationPriority: Operation.QueuePriority {
        switch self {
        case .low: .low
        case .normal: .normal
        case .high: .veryHigh
        }
    }
}

@MainActor
private final class InFlightLoad<Value> {
    var operation: BlockOperation?
    var activeOperationID: UUID
    var isOnSelectedQueue: Bool
    var waiters: [UUID: CheckedContinuation<Value?, Never>] = [:]
    var isFinished = false

    init(operation: BlockOperation, operationID: UUID, isOnSelectedQueue: Bool) {
        self.operation = operation
        self.activeOperationID = operationID
        self.isOnSelectedQueue = isOnSelectedQueue
    }
}

private struct DetailLoadKey: Hashable {
    let url: URL
    let maxPixelSize: Int
}

@MainActor
final class ImageCache {
    static let shared = ImageCache()

    /// Lightweight slide-transition preview (2048px ≈ 11 MiB for 3:2) so
    /// neighboring pages slide at 120Hz before settling to exact screen pixels.
    static let previewMaxPixelSize = 2048
    /// Keeps full-resolution textures safely below Metal's 16,384px 2D texture
    /// hardware limit while leaving standard 24–100MP camera files untouched.
    static let fullMaxPixelSize = 12_288
    static let defaultPreviewCacheBytes = 96 * 1024 * 1024
    static let defaultDetailCacheBytes = 192 * 1024 * 1024
    private static let maxPrefetchFileSizeBytes = 64 * 1024 * 1024

    private let fullCache: MemoryBudgetCache<URL, CachedDetailPhoto>
    private let previewCache: MemoryBudgetCache<URL, CachedPhotoPreview>
    private let selectedPreviewQueue: OperationQueue
    private let backgroundPreviewQueue: OperationQueue
    private let fullQueue: OperationQueue
    private var inFlightFull: [DetailLoadKey: InFlightLoad<CachedDetailPhoto>] = [:]
    private var inFlightPreviews: [URL: InFlightLoad<CachedPhotoPreview>] = [:]
    private var prefetchTasks: [URL: (token: UUID, task: Task<Void, Never>)] = [:]
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    var memoryUsageBytes: Int {
        fullCache.totalBytes + previewCache.totalBytes
    }

    var fullCacheBytes: Int { fullCache.totalBytes }
    var previewCacheBytes: Int { previewCache.totalBytes }
    var fullCacheLimitBytes: Int { fullCache.maxBytes }
    var previewCacheLimitBytes: Int { previewCache.maxBytes }

    init(
        previewMaxBytes: Int = defaultPreviewCacheBytes,
        detailMaxBytes: Int = defaultDetailCacheBytes,
        monitorMemoryPressure: Bool = true
    ) {
        self.previewCache = MemoryBudgetCache(maxBytes: previewMaxBytes, maxCount: 14)
        self.fullCache = MemoryBudgetCache(maxBytes: detailMaxBytes, maxCount: 6)

        // Dedicated bounded queues keep blocking ImageIO disk/SMB decodes off
        // Swift's cooperative thread pool, and separate background prefetches
        // from the currently selected photo so a slow neighbor can never stall
        // the photo on screen.
        let selectedPreviewQueue = OperationQueue()
        selectedPreviewQueue.name = "photonic.image.preview.selected"
        selectedPreviewQueue.qualityOfService = .userInitiated
        selectedPreviewQueue.maxConcurrentOperationCount = 2
        self.selectedPreviewQueue = selectedPreviewQueue

        let backgroundPreviewQueue = OperationQueue()
        backgroundPreviewQueue.name = "photonic.image.preview.background"
        backgroundPreviewQueue.qualityOfService = .utility
        backgroundPreviewQueue.maxConcurrentOperationCount = 2
        self.backgroundPreviewQueue = backgroundPreviewQueue

        let fullQueue = OperationQueue()
        fullQueue.name = "photonic.image.full"
        fullQueue.qualityOfService = .userInitiated
        fullQueue.maxConcurrentOperationCount = 1
        self.fullQueue = fullQueue

        if monitorMemoryPressure {
            installMemoryPressureMonitor()
        }
    }

    deinit {
        memoryPressureSource?.cancel()
    }

    func clear() {
        cancelPrefetches()
        fullCache.removeAll()
        previewCache.removeAll()
    }

    func trimFullResolution() {
        fullCache.removeAll()
    }

    func handleMemoryPressure(critical: Bool) {
        fullCache.removeAll()
        if critical {
            cancelPrefetches()
            previewCache.removeAll()
        } else {
            previewCache.trim(toBytes: previewCache.maxBytes / 2)
        }
    }

    func cachedDetailPhoto(for url: URL, minPixelSize: Int = 1) -> CachedDetailPhoto? {
        guard let cached = fullCache.value(forKey: url),
              cached.satisfies(maxPixelSize: minPixelSize) else {
            return nil
        }
        return cached
    }

    func cachedPreview(for url: URL) -> CachedPhotoPreview? {
        previewCache.value(forKey: url)
    }

    /// Synchronous helper used by side-by-side comparison panes.
    func image(for url: URL) -> NSImage? {
        if let cached = fullCache.value(forKey: url), cached.isFullResolution {
            switch cached.photo {
            case .nsImage(let image, _):
                return image
            case .cgImage(let cgImage, _):
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            }
        }
        guard let image = NSImage(contentsOf: url) else { return nil }
        let cost = image.pixelCost
        let photo = DecodedPhoto.nsImage(image, bitmapBytes: cost)
        let detail = CachedDetailPhoto(
            photo: photo,
            nativePixelSize: photo.pixelSize,
            decodedMaxPixelSize: photo.longestPixelEdge,
            isFullResolution: true,
            isOpaque: photo.isOpaque
        )
        fullCache.insert(detail, forKey: url, cost: cost)
        return image
    }

    func prioritizePreview(for url: URL) {
        guard let existing = inFlightPreviews[url], !existing.isFinished else { return }
        promotePreviewLoadIfNeeded(existing, for: url)
    }

    func loadPreview(
        for url: URL,
        priority: PhotoLoadPriority = .normal
    ) async -> CachedPhotoPreview? {
        guard !Task.isCancelled else { return nil }
        if let cached = previewCache.value(forKey: url) {
            return cached
        }

        let load: InFlightLoad<CachedPhotoPreview>
        if let existing = inFlightPreviews[url], !existing.isFinished {
            if priority == .high {
                promotePreviewLoadIfNeeded(existing, for: url)
            } else if let existingOp = existing.operation,
                      priority.operationPriority.rawValue > existingOp.queuePriority.rawValue {
                existingOp.queuePriority = priority.operationPriority
            }
            load = existing
        } else {
            load = startPreviewLoad(for: url, priority: priority)
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    cancelPreviewWaiter(waiterID, for: url, load: load)
                    return
                }
                if load.isFinished {
                    continuation.resume(returning: previewCache.value(forKey: url))
                    return
                }
                load.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self, weak load] in
                guard let self, let load else { return }
                self.cancelPreviewWaiter(waiterID, for: url, load: load)
            }
        }
    }

    /// Loads the photo at least up to `maxPixelSize` (clamped to native resolution
    /// and `fullMaxPixelSize`), ensuring 1:1 Retina sharpness for the live display
    /// size and full native detail when zoomed in.
    func loadDetailPhoto(
        for url: URL,
        maxPixelSize: Int = fullMaxPixelSize
    ) async -> CachedDetailPhoto? {
        guard !Task.isCancelled else { return nil }
        let targetMax = min(max(maxPixelSize, 1), Self.fullMaxPixelSize)

        if let cached = fullCache.value(forKey: url),
           cached.satisfies(maxPixelSize: targetMax) {
            return cached
        }
        if let cachedPreview = previewCache.value(forKey: url),
           cachedPreview.satisfies(maxPixelSize: targetMax) {
            let detail = CachedDetailPhoto(
                photo: cachedPreview.photo,
                nativePixelSize: cachedPreview.nativePixelSize,
                decodedMaxPixelSize: cachedPreview.decodedMaxPixelSize,
                isFullResolution: cachedPreview.isFullResolution,
                isOpaque: cachedPreview.isOpaque
            )
            fullCache.insert(detail, forKey: url, cost: detail.bitmapBytes)
            return detail
        }

        let key = DetailLoadKey(url: url, maxPixelSize: targetMax)
        let load: InFlightLoad<CachedDetailPhoto>
        if let existing = inFlightFull[key], !existing.isFinished {
            existing.operation?.queuePriority = .veryHigh
            load = existing
        } else {
            let operation = BlockOperation()
            let operationID = UUID()
            operation.queuePriority = .veryHigh
            let created = InFlightLoad<CachedDetailPhoto>(
                operation: operation,
                operationID: operationID,
                isOnSelectedQueue: true
            )
            inFlightFull[key] = created

            operation.addExecutionBlock { [weak self, weak operation, weak created] in
                autoreleasepool {
                    guard let operation, !operation.isCancelled else {
                        Task { @MainActor [weak self, weak created] in
                            guard let self, let created else { return }
                            self.finishDetailLoad(created, operationID: operationID, for: key, frame: nil, wasCancelled: true)
                        }
                        return
                    }
                    let frame = PhotoLoader.decodeDetailSync(
                        url,
                        maxPixelSize: targetMax,
                        isCancelled: { operation.isCancelled }
                    )
                    let cancelled = operation.isCancelled
                    Task { @MainActor [weak self, weak created] in
                        guard let self, let created else { return }
                        self.finishDetailLoad(created, operationID: operationID, for: key, frame: frame, wasCancelled: cancelled)
                    }
                }
            }
            fullQueue.addOperation(operation)
            load = created
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    cancelDetailWaiter(waiterID, for: key, load: load)
                    return
                }
                if load.isFinished {
                    continuation.resume(returning: cachedDetailPhoto(for: url, minPixelSize: targetMax))
                    return
                }
                load.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self, weak load] in
                guard let self, let load else { return }
                self.cancelDetailWaiter(waiterID, for: key, load: load)
            }
        }
    }

    /// Pre-decodes lightweight slide previews for adjacent photos so rapid slides
    /// and trackpad peeks hit RAM synchronously on frame zero. Skips giant
    /// files (> 64 MiB) during background prefetch to prevent large RAM spikes.
    func prefetchPreviews(for urls: [URL]) {
        guard previewCache.maxBytes > 0 else {
            cancelPrefetches()
            return
        }

        let desired = Set(urls)
        for (url, entry) in prefetchTasks where !desired.contains(url) {
            entry.task.cancel()
            prefetchTasks.removeValue(forKey: url)
        }

        for url in urls {
            guard previewCache.peekValue(forKey: url) == nil,
                  fullCache.peekValue(forKey: url) == nil,
                  prefetchTasks[url] == nil else { continue }
            if let fileSize = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               fileSize > Self.maxPrefetchFileSizeBytes {
                continue
            }
            let token = UUID()
            let task = Task(priority: .utility) { [weak self] in
                guard let self else { return }
                _ = await self.loadPreview(for: url, priority: .low)
                if self.prefetchTasks[url]?.token == token {
                    self.prefetchTasks.removeValue(forKey: url)
                }
            }
            prefetchTasks[url] = (token: token, task: task)
        }
    }

    func cancelPrefetches() {
        prefetchTasks.values.forEach { $0.task.cancel() }
        prefetchTasks.removeAll()
    }

    /// Rounds the physical rendered pixel edge up to a 256px bucket at fit-to-window
    /// so every display renders at >= 1:1 native Retina pixels, and scales on demand
    /// when zooming in (immediately covering 33MP camera files while avoiding
    /// unneeded 12K decodes on ultra-large files until deeply zoomed).
    static func targetPixelSize(
        renderedPointSize: CGSize,
        displayScale: CGFloat,
        zoom: Double
    ) -> Int {
        let scale = max(displayScale, 1)
        let renderedEdge = max(renderedPointSize.width, renderedPointSize.height) * scale
        guard renderedEdge.isFinite && renderedEdge > 0 else {
            return zoom > 1.01 ? fullMaxPixelSize : previewMaxPixelSize
        }
        if zoom > 1.01 {
            let zoomedEdge = renderedEdge * zoom
            let zoomBucket = Int(ceil(zoomedEdge / 1024.0)) * 1024
            return min(max(zoomBucket, 7168), fullMaxPixelSize)
        }
        let bucket = Int(ceil(renderedEdge / 256.0)) * 256
        return min(max(bucket, previewMaxPixelSize), fullMaxPixelSize)
    }

    private func installMemoryPressureMonitor() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self, weak source] in
            guard let source else { return }
            let isCritical = source.data.contains(.critical)
            MainActor.assumeIsolated {
                self?.handleMemoryPressure(critical: isCritical)
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    private func startPreviewLoad(
        for url: URL,
        priority: PhotoLoadPriority
    ) -> InFlightLoad<CachedPhotoPreview> {
        let onSelectedQueue = priority == .high
        let operation = makePreviewOperation(priority: priority)
        let operationID = UUID()
        let load = InFlightLoad<CachedPhotoPreview>(
            operation: operation,
            operationID: operationID,
            isOnSelectedQueue: onSelectedQueue
        )
        inFlightPreviews[url] = load
        attachPreviewExecutionBlock(to: operation, operationID: operationID, load: load, url: url)
        (onSelectedQueue ? selectedPreviewQueue : backgroundPreviewQueue).addOperation(operation)
        return load
    }

    private func promotePreviewLoadIfNeeded(
        _ load: InFlightLoad<CachedPhotoPreview>,
        for url: URL
    ) {
        load.operation?.queuePriority = .veryHigh
        guard !load.isOnSelectedQueue,
              let superseded = load.operation,
              !superseded.isExecuting,
              !superseded.isFinished else {
            return
        }
        let promoted = makePreviewOperation(priority: .high)
        let promotedID = UUID()
        load.operation = promoted
        load.activeOperationID = promotedID
        load.isOnSelectedQueue = true
        superseded.cancel()
        attachPreviewExecutionBlock(to: promoted, operationID: promotedID, load: load, url: url)
        selectedPreviewQueue.addOperation(promoted)
    }

    private func makePreviewOperation(priority: PhotoLoadPriority) -> BlockOperation {
        let operation = BlockOperation()
        operation.queuePriority = priority.operationPriority
        return operation
    }

    private func attachPreviewExecutionBlock(
        to operation: BlockOperation,
        operationID: UUID,
        load: InFlightLoad<CachedPhotoPreview>,
        url: URL
    ) {
        let maxPixelSize = Self.previewMaxPixelSize
        operation.addExecutionBlock { [weak self, weak operation, weak load] in
            autoreleasepool {
                guard let operation, !operation.isCancelled else {
                    Task { @MainActor [weak self, weak load] in
                        guard let self, let load else { return }
                        self.finishPreviewLoad(load, operationID: operationID, for: url, frame: nil, wasCancelled: true)
                    }
                    return
                }
                let frame = PhotoLoader.decodePreviewSync(
                    url,
                    maxPixelSize: maxPixelSize,
                    isCancelled: { operation.isCancelled }
                )
                let cancelled = operation.isCancelled
                Task { @MainActor [weak self, weak load] in
                    guard let self, let load else { return }
                    self.finishPreviewLoad(load, operationID: operationID, for: url, frame: frame, wasCancelled: cancelled)
                }
            }
        }
    }

    private func finishPreviewLoad(
        _ load: InFlightLoad<CachedPhotoPreview>,
        operationID: UUID,
        for url: URL,
        frame: PhotoLoader.Preview?,
        wasCancelled: Bool
    ) {
        guard load.activeOperationID == operationID, !load.isFinished else {
            return
        }
        load.isFinished = true
        load.operation = nil
        if inFlightPreviews[url] === load {
            inFlightPreviews.removeValue(forKey: url)
        }

        let preview: CachedPhotoPreview?
        if !wasCancelled, let frame {
            let decoded = DecodedPhoto.cgImage(frame.image, bitmapBytes: frame.bitmapBytes)
            let cached = CachedPhotoPreview(
                photo: decoded,
                nativePixelSize: frame.nativeSize,
                decodedMaxPixelSize: max(frame.image.width, frame.image.height),
                isFullResolution: frame.isFullResolution,
                isMultiFrame: frame.isMultiFrame,
                isOpaque: frame.isOpaque
            )
            previewCache.insert(cached, forKey: url, cost: cached.bitmapBytes)
            if cached.isFullResolution, fullCache.peekValue(forKey: url) == nil {
                let detail = CachedDetailPhoto(
                    photo: decoded,
                    nativePixelSize: frame.nativeSize,
                    decodedMaxPixelSize: cached.decodedMaxPixelSize,
                    isFullResolution: true,
                    isOpaque: frame.isOpaque
                )
                fullCache.insert(detail, forKey: url, cost: cached.bitmapBytes)
            }
            preview = cached
        } else {
            preview = nil
        }

        let waiters = load.waiters.values
        load.waiters.removeAll()
        for continuation in waiters {
            continuation.resume(returning: preview)
        }
    }

    private func cancelPreviewWaiter(
        _ waiterID: UUID,
        for url: URL,
        load: InFlightLoad<CachedPhotoPreview>
    ) {
        if let continuation = load.waiters.removeValue(forKey: waiterID) {
            continuation.resume(returning: nil)
        }
        if load.waiters.isEmpty && !load.isFinished {
            load.operation?.cancel()
            load.operation = nil
            load.isFinished = true
            if inFlightPreviews[url] === load {
                inFlightPreviews.removeValue(forKey: url)
            }
        }
    }

    private func finishDetailLoad(
        _ load: InFlightLoad<CachedDetailPhoto>,
        operationID: UUID,
        for key: DetailLoadKey,
        frame: PhotoLoader.DetailImage?,
        wasCancelled: Bool
    ) {
        guard load.activeOperationID == operationID, !load.isFinished else {
            return
        }
        load.isFinished = true
        load.operation = nil
        if inFlightFull[key] === load {
            inFlightFull.removeValue(forKey: key)
        }

        let detail: CachedDetailPhoto?
        if !wasCancelled, let frame {
            switch frame {
            case .cgImage(let cgImage, let nativeSize, let isFullResolution, let isOpaque, let bitmapBytes):
                let decoded = DecodedPhoto.cgImage(cgImage, bitmapBytes: bitmapBytes)
                let built = CachedDetailPhoto(
                    photo: decoded,
                    nativePixelSize: nativeSize,
                    decodedMaxPixelSize: max(cgImage.width, cgImage.height),
                    isFullResolution: isFullResolution,
                    isOpaque: isOpaque
                )
                // Only replace an existing cached entry if this one is at least as sharp.
                if let existing = fullCache.peekValue(forKey: key.url),
                   existing.decodedMaxPixelSize > built.decodedMaxPixelSize && !built.isFullResolution {
                    detail = existing
                } else {
                    fullCache.insert(built, forKey: key.url, cost: bitmapBytes)
                    detail = built
                }
            case .multiFrameData(let data):
                if let image = NSImage(data: data) {
                    let cost = max(data.count, image.pixelCost)
                    let decoded = DecodedPhoto.nsImage(image, bitmapBytes: cost)
                    let built = CachedDetailPhoto(
                        photo: decoded,
                        nativePixelSize: decoded.pixelSize,
                        decodedMaxPixelSize: decoded.longestPixelEdge,
                        isFullResolution: true,
                        isOpaque: decoded.isOpaque
                    )
                    fullCache.insert(built, forKey: key.url, cost: cost)
                    detail = built
                } else {
                    detail = nil
                }
            }
        } else {
            detail = nil
        }

        let waiters = load.waiters.values
        load.waiters.removeAll()
        for continuation in waiters {
            continuation.resume(returning: detail)
        }
    }

    private func cancelDetailWaiter(
        _ waiterID: UUID,
        for key: DetailLoadKey,
        load: InFlightLoad<CachedDetailPhoto>
    ) {
        if let continuation = load.waiters.removeValue(forKey: waiterID) {
            continuation.resume(returning: nil)
        }
        if load.waiters.isEmpty && !load.isFinished {
            load.operation?.cancel()
            load.operation = nil
            load.isFinished = true
            if inFlightFull[key] === load {
                inFlightFull.removeValue(forKey: key)
            }
        }
    }
}

private extension NSImage {
    var pixelCost: Int {
        if let cgImage = cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return max(1, cgImage.bytesPerRow * cgImage.height)
        }
        if let rep = representations.max(by: { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }),
           rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return rep.pixelsWide * rep.pixelsHigh * 4
        }
        return max(1, Int(size.width * size.height * 4))
    }
}

enum PhotoLoader {
    struct Preview: Sendable {
        let image: CGImage
        let nativeSize: CGSize
        let isFullResolution: Bool
        let isMultiFrame: Bool
        let isOpaque: Bool
        let bitmapBytes: Int
    }

    enum DetailImage: Sendable {
        case cgImage(
            CGImage,
            nativeSize: CGSize,
            isFullResolution: Bool,
            isOpaque: Bool,
            bitmapBytes: Int
        )
        case multiFrameData(Data)
    }

    private static let chunkSize = 256 * 1024
    private static let chunkedReadSizeThreshold = 4 * 1024 * 1024

    // Synchronous worker helpers executed on ImageCache's dedicated OperationQueues.
    // Always build from the real image so DSLR/iPhone embedded 160px EXIF thumbnails
    // never flash blurry during slides.
    static func decodePreviewSync(
        _ url: URL,
        maxPixelSize: Int = 2048,
        isCancelled: () -> Bool = { false }
    ) -> Preview? {
        autoreleasepool {
            guard !isCancelled(),
                  let source = makeImageSource(for: url, isCancelled: isCancelled),
                  let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = info[kCGImagePropertyPixelWidth] as? Int,
                  let height = info[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0,
                  !isCancelled() else { return nil }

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
                  !isCancelled() else { return nil }

            let isMultiFrame = frameCount > 1
            let isFullResolution = !isMultiFrame
                && image.width >= Int(nativeSize.width)
                && image.height >= Int(nativeSize.height)
            return Preview(
                image: image,
                nativeSize: nativeSize,
                isFullResolution: isFullResolution,
                isMultiFrame: isMultiFrame,
                isOpaque: Self.isOpaque(image),
                bitmapBytes: max(1, image.bytesPerRow * image.height)
            )
        }
    }

    static func decodeDetailSync(
        _ url: URL,
        maxPixelSize: Int = 12_288,
        isCancelled: () -> Bool = { false }
    ) -> DetailImage? {
        autoreleasepool {
            guard !isCancelled() else { return nil }
            guard let source = makeImageSource(for: url, isCancelled: isCancelled) else {
                guard !isCancelled(),
                      let data = readCancellableData(url, isCancelled: isCancelled) else { return nil }
                return .multiFrameData(data)
            }
            // Keep AppKit's representation handling for multi-frame images (GIF/animated WebP).
            guard CGImageSourceGetCount(source) == 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0 else {
                guard !isCancelled(),
                      let data = readCancellableData(url, isCancelled: isCancelled) else { return nil }
                return .multiFrameData(data)
            }
            let rotated = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
            let nativeSize = CGSize(width: rotated ? height : width, height: rotated ? width : height)
            let targetMax = min(max(width, height), maxPixelSize)
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: targetMax,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard !isCancelled() else { return nil }
            guard let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                guard !isCancelled(),
                      let data = readCancellableData(url, isCancelled: isCancelled) else { return nil }
                return .multiFrameData(data)
            }
            guard !isCancelled() else { return nil }
            let isFullResolution = frame.width >= Int(nativeSize.width)
                && frame.height >= Int(nativeSize.height)
            return .cgImage(
                frame,
                nativeSize: nativeSize,
                isFullResolution: isFullResolution,
                isOpaque: Self.isOpaque(frame),
                bitmapBytes: max(1, frame.bytesPerRow * frame.height)
            )
        }
    }

    static func isOpaque(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            true
        default:
            false
        }
    }

    /// Uses chunked cancellable reads for network shares and large files (> 4MB)
    /// so abandoning a 20MB JPEG or 439MB PNG over SMB aborts within milliseconds
    /// instead of blocking ImageIO in an uninterruptible C call.
    private static func makeImageSource(
        for url: URL,
        isCancelled: () -> Bool
    ) -> CGImageSource? {
        guard !isCancelled() else { return nil }
        let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .fileSizeKey])
        let isNetwork = values?.volumeIsLocal == false
        let fileSize = values?.fileSize ?? 0
        if isNetwork || fileSize >= chunkedReadSizeThreshold {
            guard let data = readCancellableData(url, expectedSize: fileSize, isCancelled: isCancelled) else {
                return nil
            }
            return CGImageSourceCreateWithData(
                data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary
            )
        }
        return CGImageSourceCreateWithURL(
            url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary
        )
    }

    private static func readCancellableData(
        _ url: URL,
        expectedSize: Int = 0,
        isCancelled: () -> Bool
    ) -> Data? {
        guard !isCancelled(), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        var data = Data()
        if expectedSize > 0 && expectedSize <= 64 * 1024 * 1024 {
            data.reserveCapacity(expectedSize)
        }

        while !isCancelled() {
            let status: ChunkReadStatus = autoreleasepool {
                do {
                    guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                        return .eof
                    }
                    data.append(chunk)
                    return .continued
                } catch {
                    return .failed
                }
            }
            switch status {
            case .continued:
                continue
            case .eof:
                break
            case .failed:
                return nil
            }
            break
        }
        return (!isCancelled() && !data.isEmpty) ? data : nil
    }

    private enum ChunkReadStatus {
        case continued
        case eof
        case failed
    }
}
