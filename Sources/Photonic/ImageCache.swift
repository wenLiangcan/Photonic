import Accelerate
import AppKit
import CoreGraphics
import CoreImage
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
    let needsDeepColorUpgrade: Bool

    var bitmapBytes: Int { photo.bitmapBytes }

    func satisfies(maxPixelSize: Int) -> Bool {
        !isMultiFrame && isFullResolution && !needsDeepColorUpgrade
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

    /// True when this bitmap is far larger than a fit-to-window display needs
    /// (for example a 12K zoom decode after zooming back out). AppKit-backed
    /// multi-frame images cannot be decoded smaller, so they never qualify.
    func isOversized(for maxPixelSize: Int) -> Bool {
        guard case .cgImage = photo else { return false }
        return ImageCache.isOversized(decodedMaxPixelSize: decodedMaxPixelSize, for: maxPixelSize)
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
    /// Cache generations captured at start. A memory-pressure purge bumps the
    /// generation, so results started before it reach their waiters without
    /// repopulating the cache that was just emptied.
    let previewCacheGeneration: UInt64
    let fullCacheGeneration: UInt64
    /// Set by compact detail requests so a smaller result replaces a larger
    /// cached bitmap instead of deferring to it.
    var replacesLargerCachedEntry = false

    init(
        operation: BlockOperation,
        operationID: UUID,
        isOnSelectedQueue: Bool,
        previewCacheGeneration: UInt64,
        fullCacheGeneration: UInt64
    ) {
        self.operation = operation
        self.activeOperationID = operationID
        self.isOnSelectedQueue = isOnSelectedQueue
        self.previewCacheGeneration = previewCacheGeneration
        self.fullCacheGeneration = fullCacheGeneration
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
    nonisolated static let previewMaxPixelSize = 2048
    /// Keeps full-resolution textures safely below Metal's 16,384px 2D texture
    /// hardware limit while leaving standard 24–100MP camera files untouched.
    nonisolated static let fullMaxPixelSize = 12_288
    /// Detail targets at or above this edge come from zooming in rather than
    /// fitting the window (see `targetPixelSize`).
    nonisolated static let zoomDetailPixelSize = 7168
    static let defaultPreviewCacheBytes = 96 * 1024 * 1024
    static let defaultDetailCacheBytes = 192 * 1024 * 1024
    private static let maxPrefetchFileSizeBytes = 64 * 1024 * 1024

    private let fullCache: MemoryBudgetCache<URL, CachedDetailPhoto>
    private let previewCache: MemoryBudgetCache<URL, CachedPhotoPreview>
    private let hdrSettings: HDRDisplaySettings
    private let selectedPreviewQueue: OperationQueue
    private let backgroundPreviewQueue: OperationQueue
    private let fullQueue: OperationQueue
    private var inFlightFull: [DetailLoadKey: InFlightLoad<CachedDetailPhoto>] = [:]
    private var inFlightPreviews: [URL: InFlightLoad<CachedPhotoPreview>] = [:]
    private var prefetchTasks: [URL: (token: UUID, task: Task<Void, Never>)] = [:]
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var previewCacheGeneration: UInt64 = 0
    private var fullCacheGeneration: UInt64 = 0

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
        monitorMemoryPressure: Bool = true,
        hdrSettings: HDRDisplaySettings = .shared
    ) {
        self.previewCache = MemoryBudgetCache(maxBytes: previewMaxBytes, maxCount: 14)
        self.fullCache = MemoryBudgetCache(maxBytes: detailMaxBytes, maxCount: 6)
        self.hdrSettings = hdrSettings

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
        fullCacheGeneration &+= 1
        previewCacheGeneration &+= 1
        cancelPrefetches()
        cancelAllInFlightLoads()
        fullCache.removeAll()
        previewCache.removeAll()
    }

    func trimFullResolution() {
        fullCacheGeneration &+= 1
        cancelInFlightFullLoads()
        fullCache.removeAll()
    }

    private func cancelAllInFlightLoads() {
        let previewLoads = Array(inFlightPreviews.values)
        inFlightPreviews.removeAll()
        for load in previewLoads {
            load.isFinished = true
            load.operation?.cancel()
            load.operation = nil
            let waiters = load.waiters.values
            load.waiters.removeAll()
            for continuation in waiters {
                continuation.resume(returning: nil)
            }
        }
        selectedPreviewQueue.cancelAllOperations()
        backgroundPreviewQueue.cancelAllOperations()
        cancelInFlightFullLoads()
        DecodeMemoryBudget.shared.wakeWaiters()
    }

    private func cancelInFlightFullLoads() {
        let detailLoads = Array(inFlightFull.values)
        inFlightFull.removeAll()
        for load in detailLoads {
            load.isFinished = true
            load.operation?.cancel()
            load.operation = nil
            let waiters = load.waiters.values
            load.waiters.removeAll()
            for continuation in waiters {
                continuation.resume(returning: nil)
            }
        }
        fullQueue.cancelAllOperations()
        DecodeMemoryBudget.shared.wakeWaiters()
    }

    var hasInFlightLoads: Bool {
        !inFlightPreviews.isEmpty || !inFlightFull.isEmpty
    }

    func handleMemoryPressure(critical: Bool) {
        fullCacheGeneration &+= 1
        fullCache.removeAll()
        if critical {
            previewCacheGeneration &+= 1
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
    /// size and full native detail when zoomed in. With `preferCompact`, a cached
    /// bitmap far larger than the target (see `isOversized`) is not reused; a
    /// display-sized decode replaces it so the large one can be released.
    func loadDetailPhoto(
        for url: URL,
        maxPixelSize: Int = fullMaxPixelSize,
        preferCompact: Bool = false
    ) async -> CachedDetailPhoto? {
        guard !Task.isCancelled else { return nil }
        let targetMax = min(max(maxPixelSize, 1), Self.fullMaxPixelSize)

        if let cached = fullCache.value(forKey: url),
           cached.satisfies(maxPixelSize: targetMax),
           !(preferCompact && cached.isOversized(for: targetMax)) {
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
            if preferCompact { existing.replacesLargerCachedEntry = true }
            load = existing
        } else {
            let operation = BlockOperation()
            let operationID = UUID()
            let preferHDR = hdrSettings.isEffectivelyEnabled
            operation.queuePriority = .veryHigh
            let created = InFlightLoad<CachedDetailPhoto>(
                operation: operation,
                operationID: operationID,
                isOnSelectedQueue: true,
                previewCacheGeneration: previewCacheGeneration,
                fullCacheGeneration: fullCacheGeneration
            )
            created.replacesLargerCachedEntry = preferCompact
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
                        preferHDR: preferHDR,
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

    /// Whether a bitmap with `decodedMaxPixelSize` is wastefully large for a
    /// fit-to-window `target` (more than 1.5x edge / 2.25x pixels). Zoom-tier
    /// targets and preview-sized bitmaps never count as oversized.
    nonisolated static func isOversized(decodedMaxPixelSize: Int, for target: Int) -> Bool {
        guard target < zoomDetailPixelSize else { return false }
        let threshold = target.addingReportingOverflow(target / 2).partialValue
        return decodedMaxPixelSize > max(threshold, previewMaxPixelSize)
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

    /// Returns the exact physical rendered pixel edge at fit-to-window so detail
    /// bitmaps render 1:1 on the display backing store without double-resampling,
    /// and scales up in 1024px tiers when zooming in (immediately covering 33MP
    /// camera files while avoiding unneeded 12K decodes until deeply zoomed).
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
            return min(max(zoomBucket, zoomDetailPixelSize), fullMaxPixelSize)
        }
        let exactEdge = Int(ceil(renderedEdge))
        return min(max(exactEdge, 1), fullMaxPixelSize)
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
            isOnSelectedQueue: onSelectedQueue,
            previewCacheGeneration: previewCacheGeneration,
            fullCacheGeneration: fullCacheGeneration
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
        let preferHDR = hdrSettings.isEffectivelyEnabled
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
                    preferHDR: preferHDR,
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
                isOpaque: frame.isOpaque,
                needsDeepColorUpgrade: frame.needsDeepColorUpgrade
            )
            let canCachePreview = load.previewCacheGeneration == previewCacheGeneration
            let canCacheFull = load.fullCacheGeneration == fullCacheGeneration
            if canCachePreview {
                previewCache.insert(cached, forKey: url, cost: cached.bitmapBytes)
            }
            if canCacheFull,
               cached.isFullResolution && !cached.needsDeepColorUpgrade,
               fullCache.peekValue(forKey: url) == nil {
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
            DecodeMemoryBudget.shared.wakeWaiters()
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
        let canCache = load.fullCacheGeneration == fullCacheGeneration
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
                // Only replace an existing cached entry if this one is at least as
                // sharp, unless a compact request asked to drop the larger bitmap.
                if !load.replacesLargerCachedEntry,
                   let existing = fullCache.peekValue(forKey: key.url),
                   existing.decodedMaxPixelSize > built.decodedMaxPixelSize && !built.isFullResolution {
                    detail = existing
                } else {
                    if canCache {
                        fullCache.insert(built, forKey: key.url, cost: bitmapBytes)
                    }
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
                    if canCache {
                        fullCache.insert(built, forKey: key.url, cost: cost)
                    }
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
            DecodeMemoryBudget.shared.wakeWaiters()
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
        let needsDeepColorUpgrade: Bool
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
        preferHDR: Bool = false,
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
            let orientation = info[kCGImagePropertyOrientation] as? Int ?? 1
            let sourceDepth = info[kCGImagePropertyDepth] as? Int ?? 8
            let rotated = (5...8).contains(orientation)
            let nativeSize = CGSize(width: rotated ? height : width, height: rotated ? width : height)
            let longestEdge = max(width, height)
            let targetMax = min(maxPixelSize, longestEdge)

            guard let image = decodeScaledBitmap(
                from: source,
                rawWidth: width,
                rawHeight: height,
                orientation: orientation,
                maxPixelSize: targetMax,
                preferHDR: preferHDR,
                allowSubsampling: true,
                allowDeepColor: false,
                sourceDepth: sourceDepth,
                isCancelled: isCancelled
            ), !isCancelled() else { return nil }

            let isMultiFrame = frameCount > 1
            let isFullResolution = !isMultiFrame
                && image.width >= Int(nativeSize.width)
                && image.height >= Int(nativeSize.height)
            let needsDeepColorUpgrade = sourceDepth > 8 && !Self.isHDRImage(image)
            return Preview(
                image: image,
                nativeSize: nativeSize,
                isFullResolution: isFullResolution,
                isMultiFrame: isMultiFrame,
                isOpaque: Self.isOpaque(image),
                needsDeepColorUpgrade: needsDeepColorUpgrade,
                bitmapBytes: max(1, image.bytesPerRow * image.height)
            )
        }
    }

    static func decodeDetailSync(
        _ url: URL,
        maxPixelSize: Int = 12_288,
        preferHDR: Bool = false,
        isCancelled: () -> Bool = { false }
    ) -> DetailImage? {
        autoreleasepool {
            guard !isCancelled() else { return nil }
            guard let source = makeImageSource(for: url, isCancelled: isCancelled) else {
                guard !isCancelled(),
                      let data = readCancellableData(url, isCancelled: isCancelled) else { return nil }
                return .multiFrameData(data)
            }
            // Keep AppKit's representation handling for multi-frame images (GIF/animated WebP/AVIF).
            guard CGImageSourceGetCount(source) == 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0 else {
                guard !isCancelled(),
                      let data = readCancellableData(url, isCancelled: isCancelled) else { return nil }
                return .multiFrameData(data)
            }
            let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
            let sourceDepth = properties[kCGImagePropertyDepth] as? Int ?? 8
            let rotated = (5...8).contains(orientation)
            let nativeSize = CGSize(width: rotated ? height : width, height: rotated ? width : height)
            let targetMax = min(max(width, height), maxPixelSize)
            guard !isCancelled() else { return nil }
            guard let frame = decodeScaledBitmap(
                from: source,
                rawWidth: width,
                rawHeight: height,
                orientation: orientation,
                maxPixelSize: targetMax,
                preferHDR: preferHDR,
                allowSubsampling: false,
                allowDeepColor: true,
                sourceDepth: sourceDepth,
                isCancelled: isCancelled
            ) else {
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

    private static let defaultITUR2100Headroom: Float = 8.0

    static func isHDRImage(_ image: CGImage) -> Bool {
        if #available(macOS 15.0, *) {
            let headroom = image.contentHeadroom
            if headroom > 1.0 { return true }
            if headroom == 1.0 { return false }
        }
        guard let colorSpace = image.colorSpace else { return false }
        if CGColorSpaceUsesITUR_2100TF(colorSpace) { return true }
        if CGColorSpaceUsesExtendedRange(colorSpace),
           image.bitmapInfo.contains(.floatComponents) || image.bitsPerComponent > 8 {
            return true
        }
        return false
    }

    /// Page-aligned anonymous `mmap` buffer whose physical pages return directly
    /// to the OS on `munmap`, bypassing `libmalloc`'s `Malloc Large (empty)` cache.
    private struct MappedBitmapBuffer {
        var buffer: vImage_Buffer
        let byteCount: Int

        init?(width: Int, height: Int, bytesPerPixel: Int = 4) {
            guard width > 0, height > 0, bytesPerPixel > 0 else { return nil }
            let (rawRowBytes, rowOverflow) = width.multipliedReportingOverflow(by: bytesPerPixel)
            guard !rowOverflow else { return nil }
            let rowBytes = (rawRowBytes + 63) & ~63
            let (total, overflow) = rowBytes.multipliedReportingOverflow(by: height)
            guard !overflow, total > 0 else { return nil }
            let ptr = mmap(nil, total, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
            guard let ptr, ptr != MAP_FAILED else { return nil }
            self.buffer = vImage_Buffer(
                data: ptr,
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: rowBytes
            )
            self.byteCount = total
        }

        func deallocate() {
            if let data = buffer.data {
                munmap(data, byteCount)
            }
        }
    }

    private enum BitmapPrecision {
        /// Fast 8-bit BGRA8888 (4 bytes/pixel) for 8-bit SDR and slide previews.
        case sdr8Bit
        /// 16-bit unsigned RGBA16U (8 bytes/pixel) for 10/16-bit deep-color SDR details.
        case sdr16Bit
        /// 16-bit half-float RGBA16F (8 bytes/pixel) in BT.2100 PQ/HLG for HDR.
        case hdr16Float

        var bytesPerPixel: Int {
            switch self {
            case .sdr8Bit: 4
            case .sdr16Bit, .hdr16Float: 8
            }
        }

        var isHDR: Bool { self == .hdr16Float }
    }

    /// Decodes, scales, and applies EXIF orientation using `CGImageSourceCreateImageAtIndex`
    /// plus Accelerate's `vImage` backed by `mmap`/`munmap` instead of
    /// `CGImageSourceCreateThumbnailAtIndex`.
    ///
    /// `CGImageSourceCreateThumbnailAtIndex` internally resizes via `CGContextDrawImage`
    /// (`ripc_AcquireRIPImageData`), which retains every decoded 10–50 MiB raster inside
    /// CoreGraphics's process-global `DefaultPurgeableMallocZone` cache, while `malloc`-backed
    /// large bitmaps linger in `libmalloc`'s `Malloc Large (empty)` cache. Using `mmap`/`munmap`
    /// with `vImage` returns every physical page to macOS the instant a `CGImage` is released.
    static func decodeScaledBitmap(
        from source: CGImageSource,
        rawWidth: Int,
        rawHeight: Int,
        orientation: Int,
        maxPixelSize: Int,
        preferHDR: Bool = false,
        allowSubsampling: Bool = true,
        allowDeepColor: Bool = false,
        allowFullResolutionGainMapFallback: Bool = true,
        highQualityResampling: Bool = true,
        sourceDepth: Int = 8,
        budget: DecodeMemoryBudget = .shared,
        isCancelled: () -> Bool
    ) -> CGImage? {
        guard !isCancelled(), rawWidth > 0, rawHeight > 0, maxPixelSize > 0 else { return nil }

        let longestEdge = max(rawWidth, rawHeight)
        var decodeOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceDecodeRequest: preferHDR ? kCGImageSourceDecodeToHDR : kCGImageSourceDecodeToSDR
        ]
        if allowSubsampling {
            if longestEdge >= maxPixelSize * 8 {
                decodeOptions[kCGImageSourceSubsampleFactor] = 8
            } else if longestEdge >= maxPixelSize * 4 {
                decodeOptions[kCGImageSourceSubsampleFactor] = 4
            } else if longestEdge >= maxPixelSize * 2 {
                decodeOptions[kCGImageSourceSubsampleFactor] = 2
            }
        } else if longestEdge > ImageCache.fullMaxPixelSize {
            // For detail decodes on ultra-large (>12K) files, keep at least 2x
            // oversampling so Lanczos resampling retains full fine detail.
            if longestEdge >= maxPixelSize * 16 {
                decodeOptions[kCGImageSourceSubsampleFactor] = 8
            } else if longestEdge >= maxPixelSize * 8 {
                decodeOptions[kCGImageSourceSubsampleFactor] = 4
            } else if longestEdge >= maxPixelSize * 4 {
                decodeOptions[kCGImageSourceSubsampleFactor] = 2
            }
        }

        // Reserve the estimated peak of every transient buffer below in the
        // process-wide decode budget before ImageIO allocates its raster.
        // Use sourceDepth to avoid over-reserving 8 bpp for 8-bit SDR photos
        // when HDR display mode is enabled (HDR gain-map photos adjust after decode).
        let estimatedBytesPerPixel = ((allowDeepColor || preferHDR) && sourceDepth > 8) ? 8 : 4
        func estimate(subsampleFactor: Int) -> Int {
            estimatedTransientDecodeBytes(
                rawWidth: rawWidth,
                rawHeight: rawHeight,
                subsampleFactor: subsampleFactor,
                maxPixelSize: maxPixelSize,
                bytesPerPixel: estimatedBytesPerPixel,
                orientation: orientation
            )
        }
        let initialEstimate = estimate(subsampleFactor: decodeOptions[kCGImageSourceSubsampleFactor] as? Int ?? 1)
        guard let reservation = budget.reserve(
            initialEstimate,
            isCancelled: isCancelled
        ) else { return nil }
        defer { reservation.release() }

        let updateThresholdBytes = 8 * 1024 * 1024
        var decodedImage: CGImage?
        var precision: BitmapPrecision = .sdr8Bit
        var bytesPerPixel = 4
        var resolvedSpace: CGColorSpace?
        var resolvedFormat: vImage_CGImageFormat?
        var hdrMetadata = HDRSourceMetadata()
        var current: MappedBitmapBuffer?
        var ownsCurrent = true
        var scaledDirectly = false

        defer {
            if ownsCurrent { current?.deallocate() }
        }

        // Decode ImageIO's raster and copy it into an app-owned mmap buffer
        // inside a nested autoreleasepool, then release `decodedImage` before
        // scaling or rotation so the full-size ImageIO raster never coexists
        // with resize/orientation intermediates.
        let populated: Bool = autoreleasepool {
            var candidate = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary)
            if candidate == nil, decodeOptions[kCGImageSourceSubsampleFactor] != nil, !isCancelled() {
                decodeOptions.removeValue(forKey: kCGImageSourceSubsampleFactor)
                reservation.grow(to: estimate(subsampleFactor: 1))
                candidate = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary)
            }
            if candidate == nil, !isCancelled() {
                decodeOptions.removeValue(forKey: kCGImageSourceDecodeRequest)
                candidate = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary)
            }
            // If ImageIO subsampling skipped applying an embedded HDR gain map,
            // retry at full decode resolution so HDR headroom is preserved.
            if preferHDR,
               allowFullResolutionGainMapFallback,
               decodeOptions[kCGImageSourceSubsampleFactor] != nil,
               let currentCandidate = candidate,
               !isHDRImage(currentCandidate),
               !isCancelled(),
               sourceHasHDRGainMap(source) {
                decodeOptions.removeValue(forKey: kCGImageSourceSubsampleFactor)
                reservation.grow(to: estimate(subsampleFactor: 1))
                if let fullHDR = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary) {
                    candidate = fullHDR
                }
            }
            decodedImage = candidate
            guard let decoded = decodedImage, !isCancelled() else {
                return false
            }

            precision = if preferHDR && isHDRImage(decoded) {
                .hdr16Float
            } else if allowDeepColor && decoded.bitsPerComponent > 8 {
                .sdr16Bit
            } else {
                .sdr8Bit
            }
            bytesPerPixel = precision.bytesPerPixel
            if precision == .hdr16Float {
                hdrMetadata = HDRSourceMetadata(from: decoded)
            }
            // Update the shared decode reservation when actual decoded size
            // differs materially from the pre-decode estimate (e.g. codecs that
            // ignore subsampling or 8-bit gain-map images promoted to 16-bit HDR).
            let actualEstimate = estimatedTransientDecodeBytes(
                rawWidth: decoded.width,
                rawHeight: decoded.height,
                subsampleFactor: 1,
                maxPixelSize: maxPixelSize,
                bytesPerPixel: bytesPerPixel,
                orientation: orientation
            )
            if abs(actualEstimate - reservation.reservedBytes) >= updateThresholdBytes {
                reservation.update(to: actualEstimate)
            }

            let opaque = isOpaque(decoded)
            var activeColorSpace = resolvedColorSpace(for: decoded, useHDR: precision.isHDR)
            var format = makeVImageFormat(colorSpace: activeColorSpace, opaque: opaque, precision: precision)

            let decodedLongest = max(decoded.width, decoded.height)
            let needsDownscale = decodedLongest > maxPixelSize

            // For HDR images that need downscaling, perform Lanczos resampling in
            // linear light (`extendedLinearITUR_2020`, RGBAh) directly to the target
            // dimensions before PQ/HLG encoding. This eliminates non-linear PQ highlight
            // darkening/ringing AND avoids allocating a full-size intermediate buffer.
            if precision == .hdr16Float, needsDownscale {
                let scale = Double(maxPixelSize) / Double(decodedLongest)
                let dstWidth = max(1, Int((Double(decoded.width) * scale).rounded()))
                let dstHeight = max(1, Int((Double(decoded.height) * scale).rounded()))
                guard var directScaled = MappedBitmapBuffer(
                    width: dstWidth,
                    height: dstHeight,
                    bytesPerPixel: bytesPerPixel
                ) else {
                    return false
                }
                if renderIntoMappedBuffer(
                    decoded,
                    into: &directScaled,
                    format: &format,
                    activeColorSpace: &activeColorSpace,
                    precision: precision
                ) {
                    resolvedSpace = activeColorSpace
                    resolvedFormat = format
                    current = directScaled
                    scaledDirectly = true
                    decodedImage = nil
                    return !isCancelled()
                }
                directScaled.deallocate()
            }

            guard var fullBuf = MappedBitmapBuffer(
                width: decoded.width,
                height: decoded.height,
                bytesPerPixel: bytesPerPixel
            ) else {
                return false
            }
            guard populateMappedBuffer(
                from: decoded,
                into: &fullBuf,
                format: &format,
                activeColorSpace: &activeColorSpace,
                precision: precision
            ), !isCancelled() else {
                fullBuf.deallocate()
                return false
            }
            resolvedSpace = activeColorSpace
            resolvedFormat = format
            current = fullBuf
            decodedImage = nil
            return true
        }
        guard populated,
              var working = current,
              let activeColorSpace = resolvedSpace,
              var format = resolvedFormat else { return nil }
        current = nil
        defer {
            if ownsCurrent { working.deallocate() }
        }

        if !scaledDirectly {
            // Scale down to fit maxPixelSize while preserving aspect ratio.
            let srcWidth = Int(working.buffer.width)
            let srcHeight = Int(working.buffer.height)
            let srcLongest = max(srcWidth, srcHeight)
            if srcLongest > maxPixelSize {
                let scale = Double(maxPixelSize) / Double(srcLongest)
                let dstWidth = max(1, Int((Double(srcWidth) * scale).rounded()))
                let dstHeight = max(1, Int((Double(srcHeight) * scale).rounded()))
                guard var scaled = MappedBitmapBuffer(
                    width: dstWidth,
                    height: dstHeight,
                    bytesPerPixel: bytesPerPixel
                ) else {
                    return nil
                }
                let scaleFlags = highQualityResampling
                    ? vImage_Flags(kvImageHighQualityResampling)
                    : vImage_Flags(kvImageNoFlags)
                let tempBytes: Int = switch precision {
                case .hdr16Float:
                    vImageScale_ARGB16F(
                        &working.buffer,
                        &scaled.buffer,
                        nil,
                        scaleFlags | vImage_Flags(kvImageGetTempBufferSize)
                    )
                case .sdr16Bit:
                    vImageScale_ARGB16U(
                        &working.buffer,
                        &scaled.buffer,
                        nil,
                        scaleFlags | vImage_Flags(kvImageGetTempBufferSize)
                    )
                case .sdr8Bit:
                    vImageScale_ARGB8888(
                        &working.buffer,
                        &scaled.buffer,
                        nil,
                        scaleFlags | vImage_Flags(kvImageGetTempBufferSize)
                    )
                }
                let scaleNeed = working.byteCount + scaled.byteCount + max(0, tempBytes)
                if abs(scaleNeed - reservation.reservedBytes) >= updateThresholdBytes {
                    reservation.update(to: scaleNeed)
                }
                let smallTempThreshold = 32 * 1024
                var tempPtr: UnsafeMutableRawPointer?
                var tempIsMapped = false
                if tempBytes > smallTempThreshold {
                    let mapped = mmap(nil, tempBytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
                    if let mapped, mapped != MAP_FAILED {
                        tempPtr = mapped
                        tempIsMapped = true
                    }
                } else if tempBytes > 0 {
                    tempPtr = UnsafeMutableRawPointer.allocate(byteCount: tempBytes, alignment: 64)
                }
                defer {
                    if let tempPtr, tempBytes > 0 {
                        if tempIsMapped {
                            munmap(tempPtr, tempBytes)
                        } else {
                            tempPtr.deallocate()
                        }
                    }
                }
                let scaleErr: vImage_Error = switch precision {
                case .hdr16Float:
                    vImageScale_ARGB16F(
                        &working.buffer,
                        &scaled.buffer,
                        tempPtr,
                        scaleFlags
                    )
                case .sdr16Bit:
                    vImageScale_ARGB16U(
                        &working.buffer,
                        &scaled.buffer,
                        tempPtr,
                        scaleFlags
                    )
                case .sdr8Bit:
                    vImageScale_ARGB8888(
                        &working.buffer,
                        &scaled.buffer,
                        tempPtr,
                        scaleFlags
                    )
                }
                working.deallocate()
                working = scaled
                guard scaleErr == kvImageNoError else { return nil }
            }
        }

        guard !isCancelled() else { return nil }

        // Apply EXIF orientation (2...8) losslessly in vImage.
        if (2...8).contains(orientation) {
            let orientMultiplier = (orientation == 5 || orientation == 7) ? 3 : 2
            let orientNeed = working.byteCount * orientMultiplier
            if abs(orientNeed - reservation.reservedBytes) >= updateThresholdBytes {
                reservation.update(to: orientNeed)
            }
            let oriented: MappedBitmapBuffer? = switch precision {
            case .hdr16Float, .sdr16Bit:
                applyEXIFOrientation16Bit(orientation, to: working.buffer)
            case .sdr8Bit:
                applyEXIFOrientation(orientation, to: working.buffer)
            }
            guard let oriented else { return nil }
            working.deallocate()
            working = oriented
        }
        if reservation.reservedBytes - working.byteCount >= updateThresholdBytes {
            reservation.update(to: working.byteCount)
        }

        guard !isCancelled(), working.buffer.data != nil else { return nil }

        switch precision {
        case .hdr16Float:
            return makeMappedHDRCGImage(
                buffer: working,
                ownsBuffer: &ownsCurrent,
                colorSpace: activeColorSpace,
                bitmapInfo: format.bitmapInfo,
                sourceMetadata: hdrMetadata
            )
        case .sdr16Bit, .sdr8Bit:
            // Use `vImageCreateCGImageFromBuffer` for both 8-bit and 16-bit integer SDR.
            // Unlike `CGDataProviderCreateWithData`, vImage's image-provider-backed CGImage
            // uploads zero-copy in CoreAnimation without allocating a temporary `Malloc Large`
            // CPU copy that lingers in `libmalloc`'s empty pool after the photo closes.
            let byteCount = working.byteCount
            var error = kvImageNoError
            guard let cgImage = withExtendedLifetime(activeColorSpace, {
                vImageCreateCGImageFromBuffer(
                    &working.buffer,
                    &format,
                    { userData, data in
                        if let data {
                            munmap(data, Int(bitPattern: userData))
                        }
                    },
                    UnsafeMutableRawPointer(bitPattern: byteCount),
                    vImage_Flags(kvImageNoAllocate),
                    &error
                )?.takeRetainedValue()
            }), error == kvImageNoError else {
                return nil
            }
            // Ownership of `working.buffer.data` now belongs to `cgImage` (which `munmap`s on dealloc).
            ownsCurrent = false
            return cgImage
        }
    }

    /// Copies pixels from `decoded` into the caller-owned `mmap` buffer.
    /// Uses `vImageBuffer_InitWithCGImage` on supported formats and falls back to
    /// `CIContext.render(toBitmap:)` into the `mmap` buffer for packed 10-bit pixel
    /// formats (such as `kCGImagePixelFormatRGB101010` from 10-bit SDR/HDR AVIFs
    /// and Ultra HDR JPEGs) that `vImageBuffer_InitWithCGImage` rejects with
    /// `kvImageInvalidImageFormat`. Avoiding `CGContext.draw` prevents CoreGraphics's
    /// process-global RIP cache (`ripc_AcquireRIPImageData`) from permanently pinning
    /// decoded non-volatile `IOSurface` buffers after images are closed.
    private static func populateMappedBuffer(
        from decoded: CGImage,
        into target: inout MappedBitmapBuffer,
        format: inout vImage_CGImageFormat,
        activeColorSpace: inout CGColorSpace,
        precision: BitmapPrecision
    ) -> Bool {
        let savedBuffer = target.buffer
        let initError = vImageBuffer_InitWithCGImage(
            &target.buffer,
            &format,
            nil,
            decoded,
            vImage_Flags(kvImageNoAllocate)
        )
        if initError == kvImageNoError {
            return true
        }
        // `vImageBuffer_InitWithCGImage` zeroes `width`/`height` on failure
        // (e.g., `kvImageInvalidImageFormat` on 10-bit packed RGB101010 AVIFs).
        target.buffer = savedBuffer

        if renderIntoMappedBuffer(
            decoded,
            into: &target,
            format: &format,
            activeColorSpace: &activeColorSpace,
            precision: precision
        ) {
            return true
        }

        if let fallbackSpace = fallbackColorSpace(useHDR: precision.isHDR) {
            activeColorSpace = fallbackSpace
            format.colorSpace = Unmanaged.passUnretained(activeColorSpace)
            target.buffer = savedBuffer
            if vImageBuffer_InitWithCGImage(
                &target.buffer,
                &format,
                nil,
                decoded,
                vImage_Flags(kvImageNoAllocate)
            ) == kvImageNoError {
                return true
            }
            target.buffer = savedBuffer
            return renderIntoMappedBuffer(
                decoded,
                into: &target,
                format: &format,
                activeColorSpace: &activeColorSpace,
                precision: precision
            )
        }
        return false
    }

    /// Renders `decoded` directly into the `mmap`-backed buffer via a non-caching
    /// `CIContext`, bypassing CoreGraphics's global RIP image cache so ImageIO /
    /// MediaToolbox `IOSurface`s can be released completely once the photo closes.
    /// When `target` is smaller than `decoded`, applies `CILanczosScaleTransform`
    /// in linear floating-point working space for physically accurate resampling.
    private static func renderIntoMappedBuffer(
        _ decoded: CGImage,
        into target: inout MappedBitmapBuffer,
        format: inout vImage_CGImageFormat,
        activeColorSpace: inout CGColorSpace,
        precision: BitmapPrecision
    ) -> Bool {
        guard let ptr = target.buffer.data else { return false }
        let width = Int(target.buffer.width)
        let height = Int(target.buffer.height)
        guard width > 0, height > 0 else { return false }

        let targetColorSpace: CGColorSpace
        if activeColorSpace.model == .rgb, activeColorSpace.supportsOutput {
            targetColorSpace = activeColorSpace
        } else if let fallback = fallbackColorSpace(useHDR: precision.isHDR) {
            targetColorSpace = fallback
        } else {
            return false
        }

        var ciImage = CIImage(cgImage: decoded)
        if width != decoded.width || height != decoded.height {
            let scaleX = Double(width) / Double(decoded.width)
            let scaleY = Double(height) / Double(decoded.height)
            ciImage = ciImage
                .clampedToExtent()
                .applyingFilter("CILanczosScaleTransform", parameters: [
                    kCIInputScaleKey: scaleY,
                    kCIInputAspectRatioKey: scaleX / scaleY
                ])
                .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        }

        let ciFormat: CIFormat = switch precision {
        case .hdr16Float: .RGBAh
        case .sdr16Bit: .RGBA16
        case .sdr8Bit: .BGRA8
        }
        let ciContext = precision == .hdr16Float ? sharedHDRSoftwareCIContext : sharedSDRSoftwareCIContext
        ciContext.render(
            ciImage,
            toBitmap: ptr,
            rowBytes: target.buffer.rowBytes,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            format: ciFormat,
            colorSpace: targetColorSpace
        )
        ciContext.clearCaches()

        activeColorSpace = targetColorSpace
        format.colorSpace = Unmanaged.passUnretained(activeColorSpace)
        let opaque = isOpaque(decoded)
        switch precision {
        case .hdr16Float:
            format.bitmapInfo = CGBitmapInfo(
                rawValue: CGBitmapInfo.floatComponents.rawValue
                    | CGBitmapInfo.byteOrder16Little.rawValue
                    | (opaque ? CGImageAlphaInfo.noneSkipLast.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue)
            )
        case .sdr16Bit:
            format.bitmapInfo = CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder16Little.rawValue
                    | (opaque ? CGImageAlphaInfo.noneSkipLast.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue)
            )
        case .sdr8Bit:
            format.bitmapInfo = CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                    | (opaque ? CGImageAlphaInfo.noneSkipFirst.rawValue : CGImageAlphaInfo.premultipliedFirst.rawValue)
            )
        }
        return true
    }

    private static let sharedHDRSoftwareCIContext: CIContext = {
        var options: [CIContextOption: Any] = [
            .cacheIntermediates: false,
            .useSoftwareRenderer: true,
            .workingFormat: CIFormat.RGBAh
        ]
        if let linear2020 = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020) {
            options[.workingColorSpace] = linear2020
        }
        return CIContext(options: options)
    }()

    private static let sharedSDRSoftwareCIContext: CIContext = {
        var options: [CIContextOption: Any] = [
            .cacheIntermediates: false,
            .useSoftwareRenderer: true,
            .workingFormat: CIFormat.RGBAh
        ]
        if let linearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) {
            options[.workingColorSpace] = linearP3
        }
        return CIContext(options: options)
    }()

    private static func sourceHasHDRGainMap(_ source: CGImageSource) -> Bool {
        if CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil {
            return true
        }
        if #available(macOS 15.0, *),
           CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil {
            return true
        }
        return false
    }

    private struct HDRSourceMetadata {
        let contentHeadroom: Float
        let usesITUR2100: Bool
        let contentAverageLightLevel: Float

        init() {
            contentHeadroom = 0
            usesITUR2100 = false
            contentAverageLightLevel = 0
        }

        init(from source: CGImage) {
            usesITUR2100 = source.colorSpace.map(CGColorSpaceUsesITUR_2100TF) == true
            if #available(macOS 15.0, *) {
                contentHeadroom = source.contentHeadroom
            } else {
                contentHeadroom = 0
            }
            if #available(macOS 26.0, *) {
                contentAverageLightLevel = source.contentAverageLightLevel
            } else {
                contentAverageLightLevel = 0
            }
        }
    }

    /// Wraps an `mmap`-backed 16-bit half-float `MappedBitmapBuffer` directly in a
    /// `CGImage` via `CGDataProvider`. Unlike `vImageCreateCGImageFromBuffer` (which
    /// strips `kCGBitmapFloatComponents` for 16F formats), direct `CGImage` creation
    /// preserves half-float extended-range pixels, HDR headroom, and zero-copy `munmap`.
    private static func makeMappedHDRCGImage(
        buffer: MappedBitmapBuffer,
        ownsBuffer: inout Bool,
        colorSpace: CGColorSpace,
        bitmapInfo: CGBitmapInfo,
        sourceMetadata: HDRSourceMetadata
    ) -> CGImage? {
        guard let ptr = buffer.buffer.data else { return nil }
        let byteCount = buffer.byteCount
        guard let provider = CGDataProvider(
            dataInfo: UnsafeMutableRawPointer(bitPattern: byteCount),
            data: ptr,
            size: byteCount,
            releaseData: { info, data, _ in
                munmap(UnsafeMutableRawPointer(mutating: data), Int(bitPattern: info))
            }
        ) else {
            return nil
        }
        // Ownership of `ptr` now belongs to `provider` (which `munmap`s on dealloc).
        ownsBuffer = false

        let width = Int(buffer.buffer.width)
        let height = Int(buffer.buffer.height)
        let rowBytes = buffer.buffer.rowBytes

        let built: CGImage?
        if #available(macOS 15.0, *) {
            let sourceHeadroom = sourceMetadata.contentHeadroom
            let sourceUsesITUR2100 = sourceMetadata.usesITUR2100
            let initialHeadroom: Float
            if sourceHeadroom >= 1.0 {
                initialHeadroom = sourceHeadroom
            } else if sourceUsesITUR2100 {
                initialHeadroom = Self.defaultITUR2100Headroom
            } else if #available(macOS 26.0, *) {
                // Extended-range sources without explicit headroom (e.g. OpenEXR):
                // calculate true peak headroom below without triggering RIP caching on PQ/HLG AVIFs.
                initialHeadroom = 0.0
            } else if CGColorSpaceUsesITUR_2100TF(colorSpace) {
                initialHeadroom = Self.defaultITUR2100Headroom
            } else {
                initialHeadroom = 0.0
            }
            built = CGImage(
                headroom: initialHeadroom,
                width: width,
                height: height,
                bitsPerComponent: 16,
                bitsPerPixel: 64,
                bytesPerRow: rowBytes,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        } else {
            built = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 16,
                bitsPerPixel: 64,
                bytesPerRow: rowBytes,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        }

        guard var result = built else { return nil }
        if #available(macOS 26.0, *) {
            if result.contentHeadroom == 0.0 {
                if let tagged = result.copyWithCalculatedHDRStats() {
                    result = tagged
                }
                if result.contentHeadroom <= 1.0,
                   CGColorSpaceUsesITUR_2100TF(colorSpace),
                   let tagged = CGImageCreateCopyWithContentHeadroom(Self.defaultITUR2100Headroom, result) {
                    result = tagged
                }
            } else {
                let avll = sourceMetadata.contentAverageLightLevel
                if avll > 0, let tagged = result.copy(contentAverageLightLevel: avll) {
                    result = tagged
                }
            }
        }
        return result
    }

    private static func resolvedColorSpace(for decoded: CGImage, useHDR: Bool) -> CGColorSpace {
        if useHDR {
            // SwiftUI's `Image` / `ImageLayer` only promotes a `CGImage` to
            // `CADynamicRangeHigh` / EDR when its color space uses an ITU-R BT.2100
            // transfer function (PQ/HLG); extended-linear spaces remain clamped to
            // standard dynamic range. Target canonical BT.2100 PQ (or HLG for HLG
            // sources) in 16-bit half-float so every HDR format (Ultra HDR JPEG,
            // HEIC gain map, PQ/HLG AVIF/HIF/PNG, OpenEXR) displays in true HDR.
            if let sourceSpace = decoded.colorSpace,
               CGColorSpaceIsHLGBased(sourceSpace),
               let hlg = CGColorSpace(name: CGColorSpace.itur_2100_HLG) {
                return hlg
            }
            if let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ) {
                return pq
            }
            return fallbackColorSpace(useHDR: true) ?? CGColorSpaceCreateDeviceRGB()
        }
        if let sourceSpace = decoded.colorSpace,
           sourceSpace.model == .rgb,
           sourceSpace.supportsOutput,
           !CGColorSpaceUsesExtendedRange(sourceSpace),
           !CGColorSpaceUsesITUR_2100TF(sourceSpace) {
            return sourceSpace
        }
        return CGColorSpace(name: CGColorSpace.displayP3)
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
    }

    private static func makeVImageFormat(
        colorSpace: CGColorSpace,
        opaque: Bool,
        precision: BitmapPrecision
    ) -> vImage_CGImageFormat {
        switch precision {
        case .hdr16Float:
            let alphaInfo: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGBitmapInfo.floatComponents.rawValue
                    | CGBitmapInfo.byteOrder16Little.rawValue
                    | alphaInfo.rawValue
            )
            return vImage_CGImageFormat(
                bitsPerComponent: 16,
                bitsPerPixel: 64,
                colorSpace: Unmanaged.passUnretained(colorSpace),
                bitmapInfo: bitmapInfo,
                version: 0,
                decode: nil,
                renderingIntent: .defaultIntent
            )
        case .sdr16Bit:
            let alphaInfo: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder16Little.rawValue | alphaInfo.rawValue
            )
            return vImage_CGImageFormat(
                bitsPerComponent: 16,
                bitsPerPixel: 64,
                colorSpace: Unmanaged.passUnretained(colorSpace),
                bitmapInfo: bitmapInfo,
                version: 0,
                decode: nil,
                renderingIntent: .defaultIntent
            )
        case .sdr8Bit:
            let alphaInfo: CGImageAlphaInfo = opaque ? .noneSkipFirst : .premultipliedFirst
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Little.rawValue | alphaInfo.rawValue
            )
            return vImage_CGImageFormat(
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                colorSpace: Unmanaged.passUnretained(colorSpace),
                bitmapInfo: bitmapInfo,
                version: 0,
                decode: nil,
                renderingIntent: .defaultIntent
            )
        }
    }

    private static func fallbackColorSpace(useHDR: Bool) -> CGColorSpace? {
        if useHDR {
            return CGColorSpace(name: CGColorSpace.itur_2100_PQ)
                ?? CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
                ?? CGColorSpace(name: CGColorSpace.extendedSRGB)
                ?? CGColorSpaceCreateDeviceRGB()
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    /// Transforms a 4×16-bit (RGBA16F or RGBA16U) buffer from raw EXIF orientation (2...8) into `.up`.
    private static func applyEXIFOrientation16Bit(_ orientation: Int, to source: vImage_Buffer) -> MappedBitmapBuffer? {
        var src = source
        let w = Int(source.width)
        let h = Int(source.height)
        let swapsAxes = (5...8).contains(orientation)
        guard var dst = MappedBitmapBuffer(
            width: swapsAxes ? h : w,
            height: swapsAxes ? w : h,
            bytesPerPixel: 8
        ) else {
            return nil
        }

        var bg: [UInt16] = [0, 0, 0, 0]
        var err = kvImageNoError

        switch orientation {
        case 2: // Flip horizontal
            err = vImageHorizontalReflect_ARGB16U(&src, &dst.buffer, vImage_Flags(kvImageNoFlags))
        case 3: // Rotate 180°
            err = vImageRotate90_ARGB16U(&src, &dst.buffer, UInt8(kRotate180DegreesClockwise), &bg, vImage_Flags(kvImageNoFlags))
        case 4: // Flip vertical
            err = vImageVerticalReflect_ARGB16U(&src, &dst.buffer, vImage_Flags(kvImageNoFlags))
        case 5: // Transpose: rotate 90° CW then flip horizontal
            guard var mid = MappedBitmapBuffer(width: h, height: w, bytesPerPixel: 8) else {
                dst.deallocate()
                return nil
            }
            defer { mid.deallocate() }
            err = vImageRotate90_ARGB16U(&src, &mid.buffer, UInt8(kRotate90DegreesClockwise), &bg, vImage_Flags(kvImageNoFlags))
            if err == kvImageNoError {
                err = vImageHorizontalReflect_ARGB16U(&mid.buffer, &dst.buffer, vImage_Flags(kvImageNoFlags))
            }
        case 6: // Rotate 90° CW
            err = vImageRotate90_ARGB16U(&src, &dst.buffer, UInt8(kRotate90DegreesClockwise), &bg, vImage_Flags(kvImageNoFlags))
        case 7: // Transverse: rotate 90° CCW then flip horizontal
            guard var mid = MappedBitmapBuffer(width: h, height: w, bytesPerPixel: 8) else {
                dst.deallocate()
                return nil
            }
            defer { mid.deallocate() }
            err = vImageRotate90_ARGB16U(&src, &mid.buffer, UInt8(kRotate90DegreesCounterClockwise), &bg, vImage_Flags(kvImageNoFlags))
            if err == kvImageNoError {
                err = vImageHorizontalReflect_ARGB16U(&mid.buffer, &dst.buffer, vImage_Flags(kvImageNoFlags))
            }
        case 8: // Rotate 90° CCW
            err = vImageRotate90_ARGB16U(&src, &dst.buffer, UInt8(kRotate90DegreesCounterClockwise), &bg, vImage_Flags(kvImageNoFlags))
        default:
            dst.deallocate()
            return nil
        }

        guard err == kvImageNoError else {
            dst.deallocate()
            return nil
        }
        return dst
    }

    /// Transforms an ARGB8888 buffer from raw EXIF orientation (2...8) into `.up`.
    /// Note: `vImageRotate90_ARGB8888` operates in image-row coordinates (y downward),
    /// where `kRotate90DegreesClockwise` (3) rotates 90° clockwise visually.
    private static func applyEXIFOrientation(_ orientation: Int, to source: vImage_Buffer) -> MappedBitmapBuffer? {
        var src = source
        let w = Int(source.width)
        let h = Int(source.height)
        let swapsAxes = (5...8).contains(orientation)
        guard var dst = MappedBitmapBuffer(width: swapsAxes ? h : w, height: swapsAxes ? w : h) else {
            return nil
        }

        var bg: [UInt8] = [0, 0, 0, 0]
        var err = kvImageNoError

        switch orientation {
        case 2: // Flip horizontal
            err = vImageHorizontalReflect_ARGB8888(&src, &dst.buffer, vImage_Flags(kvImageNoFlags))
        case 3: // Rotate 180°
            err = vImageRotate90_ARGB8888(&src, &dst.buffer, UInt8(kRotate180DegreesClockwise), &bg, vImage_Flags(kvImageNoFlags))
        case 4: // Flip vertical
            err = vImageVerticalReflect_ARGB8888(&src, &dst.buffer, vImage_Flags(kvImageNoFlags))
        case 5: // Transpose: rotate 90° CW then flip horizontal
            guard var mid = MappedBitmapBuffer(width: h, height: w) else {
                dst.deallocate()
                return nil
            }
            defer { mid.deallocate() }
            err = vImageRotate90_ARGB8888(&src, &mid.buffer, UInt8(kRotate90DegreesClockwise), &bg, vImage_Flags(kvImageNoFlags))
            if err == kvImageNoError {
                err = vImageHorizontalReflect_ARGB8888(&mid.buffer, &dst.buffer, vImage_Flags(kvImageNoFlags))
            }
        case 6: // Rotate 90° CW
            err = vImageRotate90_ARGB8888(&src, &dst.buffer, UInt8(kRotate90DegreesClockwise), &bg, vImage_Flags(kvImageNoFlags))
        case 7: // Transverse: rotate 90° CCW then flip horizontal
            guard var mid = MappedBitmapBuffer(width: h, height: w) else {
                dst.deallocate()
                return nil
            }
            defer { mid.deallocate() }
            err = vImageRotate90_ARGB8888(&src, &mid.buffer, UInt8(kRotate90DegreesCounterClockwise), &bg, vImage_Flags(kvImageNoFlags))
            if err == kvImageNoError {
                err = vImageHorizontalReflect_ARGB8888(&mid.buffer, &dst.buffer, vImage_Flags(kvImageNoFlags))
            }
        case 8: // Rotate 90° CCW
            err = vImageRotate90_ARGB8888(&src, &dst.buffer, UInt8(kRotate90DegreesCounterClockwise), &bg, vImage_Flags(kvImageNoFlags))
        default:
            dst.deallocate()
            return nil
        }

        guard err == kvImageNoError else {
            dst.deallocate()
            return nil
        }
        return dst
    }

    /// Materializes an uncached `CGImage` into an app-owned `mmap`/`munmap`-backed
    /// `CGImage` (BGRA8888 for SDR, RGBA16F for HDR) so ImageIO's
    /// `DefaultPurgeableMallocZone` and CoreGraphics's RIP cache never retain
    /// decoded bitmaps after Photonic clears its caches.
    static func materializeMappedBitmap(
        _ decoded: CGImage,
        preserveHDR: Bool = false,
        budget: DecodeMemoryBudget = .shared,
        isCancelled: () -> Bool = { false }
    ) -> CGImage? {
        let precision: BitmapPrecision = (preserveHDR && isHDRImage(decoded)) ? .hdr16Float : .sdr8Bit
        let bytesPerPixel = precision.bytesPerPixel
        // The source raster plus the app-owned copy coexist until this returns.
        let estimate = Double(decoded.width) * Double(decoded.height) * Double(bytesPerPixel) * 2
        guard let reservation = budget.reserve(
            Int(min(estimate, Double(Int.max / 2))),
            isCancelled: isCancelled
        ) else {
            return nil
        }
        defer { reservation.release() }
        let opaque = isOpaque(decoded)
        var activeColorSpace = resolvedColorSpace(for: decoded, useHDR: precision.isHDR)
        var format = makeVImageFormat(colorSpace: activeColorSpace, opaque: opaque, precision: precision)

        guard var current = MappedBitmapBuffer(
            width: decoded.width,
            height: decoded.height,
            bytesPerPixel: bytesPerPixel
        ) else {
            return nil
        }
        var ownsCurrent = true
        defer {
            if ownsCurrent { current.deallocate() }
        }

        guard populateMappedBuffer(
            from: decoded,
            into: &current,
            format: &format,
            activeColorSpace: &activeColorSpace,
            precision: precision
        ), current.buffer.data != nil else { return nil }

        if precision == .hdr16Float {
            return makeMappedHDRCGImage(
                buffer: current,
                ownsBuffer: &ownsCurrent,
                colorSpace: activeColorSpace,
                bitmapInfo: format.bitmapInfo,
                sourceMetadata: HDRSourceMetadata(from: decoded)
            )
        }

        let byteCount = current.byteCount
        var error = kvImageNoError
        guard let cgImage = withExtendedLifetime(activeColorSpace, {
            vImageCreateCGImageFromBuffer(
                &current.buffer,
                &format,
                { userData, data in
                    if let data {
                        munmap(data, Int(bitPattern: userData))
                    }
                },
                UnsafeMutableRawPointer(bitPattern: byteCount),
                vImage_Flags(kvImageNoAllocate),
                &error
            )?.takeRetainedValue()
        }), error == kvImageNoError else {
            return nil
        }
        ownsCurrent = false
        return cgImage
    }

    /// Estimated peak transient bytes for one `decodeScaledBitmap` call: ImageIO's
    /// decoded raster and the full-size working buffer, plus the scaled buffer,
    /// and the oriented buffer (and transpose intermediate) when rotation applies.
    static func estimatedTransientDecodeBytes(
        rawWidth: Int,
        rawHeight: Int,
        subsampleFactor: Int,
        maxPixelSize: Int,
        bytesPerPixel: Int,
        orientation: Int
    ) -> Int {
        let factor = Double(max(1, subsampleFactor))
        let width = (Double(max(rawWidth, 1)) / factor).rounded(.up)
        let height = (Double(max(rawHeight, 1)) / factor).rounded(.up)
        let bpp = Double(max(bytesPerPixel, 1))
        let sourceBytes = width * height * bpp
        let longest = max(width, height)
        let scale = longest > Double(maxPixelSize) ? Double(max(maxPixelSize, 1)) / longest : 1
        let targetBytes = (width * scale).rounded() * (height * scale).rounded() * bpp
        var total = sourceBytes * 2
        if scale < 1 { total += targetBytes }
        if (2...8).contains(orientation) { total += targetBytes }
        if orientation == 5 || orientation == 7 { total += targetBytes }
        return Int(min(total, Double(Int.max / 2)))
    }

    /// Reads up to `maxBytes` from `url` into an `mmap`/`munmap`-backed `Data`
    /// so network JPEG headers never inflate `DefaultMallocZone` (`Malloc Small`).
    static func readMappedPrefix(
        from url: URL,
        maxBytes: Int,
        isCancelled: () -> Bool = { false }
    ) -> Data? {
        guard !isCancelled(), maxBytes > 0 else { return nil }
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        let pageSize = Int(getpagesize())
        let capacity = ((maxBytes + pageSize - 1) / pageSize) * pageSize
        guard let ptr = mmap(nil, capacity, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              ptr != MAP_FAILED else {
            return nil
        }

        var totalRead = 0
        while totalRead < maxBytes, !isCancelled() {
            let n = read(fd, ptr.advanced(by: totalRead), maxBytes - totalRead)
            if n > 0 {
                totalRead += n
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                munmap(ptr, capacity)
                return nil
            }
        }

        guard !isCancelled(), totalRead > 0 else {
            munmap(ptr, capacity)
            return nil
        }
        return Data(bytesNoCopy: ptr, count: totalRead, deallocator: .custom { rawPtr, _ in
            munmap(rawPtr, capacity)
        })
    }

    /// Uses chunked cancellable reads into an `mmap`-backed buffer for network shares
    /// and large files (> 4MB) so abandoning a 20MB JPEG or 439MB PNG over SMB aborts
    /// within milliseconds and returns every byte to macOS on `munmap` without leaving
    /// freed buffers in `libmalloc`'s `Malloc Large (empty)` deferred-reclaim pool.
    static func makeImageSource(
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

    static func readCancellableData(
        _ url: URL,
        expectedSize: Int = 0,
        isCancelled: () -> Bool,
        onGrow: (() -> Void)? = nil
    ) -> Data? {
        guard !isCancelled() else { return nil }
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        let pageSize = Int(getpagesize())
        func alignToPage(_ size: Int) -> Int {
            let clamped = max(size, chunkSize)
            let (rounded, overflow) = clamped.addingReportingOverflow(pageSize - 1)
            guard !overflow else { return clamped }
            return (rounded / pageSize) * pageSize
        }

        var initialSize = expectedSize
        if initialSize <= 0 {
            var st = stat()
            if fstat(fd, &st) == 0, st.st_size > 0, st.st_size <= Int64(Int.max) {
                initialSize = Int(st.st_size)
            }
        }
        var capacity = alignToPage(initialSize > 0 ? initialSize : chunkSize)
        guard var buffer = mmap(nil, capacity, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              buffer != MAP_FAILED else {
            return nil
        }

        var bytesRead = 0
        while !isCancelled() {
            if bytesRead == capacity {
                // A full buffer usually means the file was exactly the expected
                // size. Probe one byte for EOF before doubling and copying.
                var probe: UInt8 = 0
                let probed = read(fd, &probe, 1)
                if probed == 0 {
                    break
                } else if probed < 0 {
                    if errno == EINTR { continue }
                    munmap(buffer, capacity)
                    return nil
                }
                let (doubled, overflow) = capacity.multipliedReportingOverflow(by: 2)
                guard !overflow else {
                    munmap(buffer, capacity)
                    return nil
                }
                onGrow?()
                let nextCapacity = alignToPage(doubled)
                guard let grown = mmap(nil, nextCapacity, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
                      grown != MAP_FAILED else {
                    munmap(buffer, capacity)
                    return nil
                }
                memcpy(grown, buffer, bytesRead)
                munmap(buffer, capacity)
                buffer = grown
                capacity = nextCapacity
                buffer.storeBytes(of: probe, toByteOffset: bytesRead, as: UInt8.self)
                bytesRead += 1
                continue
            }

            let toRead = min(chunkSize, capacity - bytesRead)
            let n = read(fd, buffer.advanced(by: bytesRead), toRead)
            if n > 0 {
                bytesRead += n
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                munmap(buffer, capacity)
                return nil
            }
        }

        guard !isCancelled(), bytesRead > 0 else {
            munmap(buffer, capacity)
            return nil
        }
        let finalCapacity = capacity
        return Data(bytesNoCopy: buffer, count: bytesRead, deallocator: .custom { rawPtr, _ in
            munmap(rawPtr, finalCapacity)
        })
    }
}
