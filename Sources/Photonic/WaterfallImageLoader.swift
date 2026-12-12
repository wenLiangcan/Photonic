import CoreGraphics
import Foundation
import ImageIO
import os

actor WaterfallImageLoader {
    static let shared = WaterfallImageLoader()

    private let thumbnailCache = ThumbnailCache()
    /// Aspect ratios outlive a folder so returning to it lays out instantly, but
    /// are strictly LRU-capped so browsing many folders cannot grow memory
    /// without bound (even mid-scan on very large folders).
    static let defaultMaxAspectRatioEntries = 10_000
    private let aspectRatioStore: AspectRatioStore
    private let aspectRatioPool = AspectRatioReadPool()
    private let decodePool = ThumbnailDecodePool()

    private let headerReaders = (0..<4).map { _ in NetworkPreviewReader() }
    private let suppliedDiskCache: NetworkThumbnailDiskCache?
    private let preferHDRProvider: @Sendable () -> Bool
    private nonisolated var diskCache: NetworkThumbnailDiskCache { suppliedDiskCache ?? .shared }

    init(
        diskCache: NetworkThumbnailDiskCache? = nil,
        maxAspectRatioEntries: Int = defaultMaxAspectRatioEntries,
        preferHDR: @escaping @Sendable () -> Bool = { HDRDisplaySettings.isSharedEffectivelyEnabled }
    ) {
        suppliedDiskCache = diskCache
        self.aspectRatioStore = AspectRatioStore(maxEntries: max(0, maxAspectRatioEntries))
        preferHDRProvider = preferHDR
    }

    var aspectRatioCacheCount: Int { aspectRatioStore.count }

    nonisolated var memoryUsageBytes: Int {
        thumbnailCache.memoryUsageBytes
    }

    nonisolated func clearThumbnailCache() {
        decodePool.cancelAll()
        thumbnailCache.clear()
    }

    nonisolated func handleMemoryPressure(critical: Bool) {
        thumbnailCache.handleMemoryPressure(critical: critical)
    }

    /// Releases decoded thumbnail bitmaps and incremental network sources when
    /// leaving Waterfall for Single view while keeping lightweight aspect ratios
    /// so returning to Waterfall lays out on frame zero without jumping.
    func releaseThumbnails() async {
        decodePool.cancelAll()
        thumbnailCache.clear()
        for reader in headerReaders {
            await reader.clearSources()
        }
    }

    func clearMemory() async {
        aspectRatioPool.cancelAll()
        aspectRatioStore.clear()
        await releaseThumbnails()
    }

    /// Synchronously returns any aspect ratios already cached in memory so
    /// WaterfallView can lay out immediately without a 4:3 placeholder jump.
    nonisolated func cachedAspectRatios(for items: [ViewerItem]) -> (ratios: [String: CGFloat], isComplete: Bool) {
        let snapshot = aspectRatioStore.snapshot(for: items)
        return (snapshot.ratios, snapshot.missing.isEmpty)
    }

    func aspectRatios(for items: [ViewerItem]) async -> [String: CGFloat] {
        guard !items.isEmpty else { return [:] }
        let snapshot = aspectRatioStore.snapshot(for: items)
        if snapshot.missing.isEmpty {
            return snapshot.ratios
        }
        let generation = snapshot.generation

        // The ordered fingerprint invalidates the saved layout on edits, replacements or reordering.
        let versions = items.compactMap(\.thumbnailVersion)
        let layoutKey = !versions.isEmpty && versions.count == items.count
            ? "layout\u{0}" + versions.joined(separator: "\u{0}") : nil
        if let layoutKey, let ratios = diskCache.ratios(for: layoutKey, count: items.count) {
            var mapped: [String: CGFloat] = [:]
            mapped.reserveCapacity(items.count)
            for (item, ratio) in zip(items, ratios) {
                mapped[item.id] = ratio
                aspectRatioStore.insert(ratio, forKey: item.thumbnailKey, ifGeneration: generation)
            }
            return mapped
        }

        var result = snapshot.ratios
        result.reserveCapacity(items.count)
        var measuredByID: [String: CGFloat] = snapshot.ratios
        measuredByID.reserveCapacity(items.count)

        let missing = snapshot.missing
        let maxConcurrency = min(6, missing.count)
        let store = aspectRatioStore
        let pool = aspectRatioPool

        await withTaskGroup(of: (ViewerItem, CGFloat?).self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard nextIndex < missing.count, !Task.isCancelled else { return }
                let item = missing[nextIndex]
                nextIndex += 1
                group.addTask { [self] in
                    guard !Task.isCancelled else { return (item, nil) }
                    if let cached = store.value(forKey: item.thumbnailKey) {
                        return (item, cached)
                    }
                    let fromHeader = item.isNetworkJPEG
                        ? await self.headerReader(for: item).aspectRatio(for: item)
                        : nil
                    guard !Task.isCancelled else { return (item, nil) }
                    if let fromHeader {
                        return (item, fromHeader)
                    }
                    let ratio = await pool.readAspectRatio(for: item.url)
                    return (item, ratio)
                }
            }

            for _ in 0..<maxConcurrency {
                enqueueNext()
            }

            while let (item, ratio) = await group.next() {
                if let ratio {
                    store.insert(ratio, forKey: item.thumbnailKey, ifGeneration: generation)
                    measuredByID[item.id] = ratio
                    result[item.id] = ratio
                } else if result[item.id] == nil {
                    result[item.id] = 4 / 3
                }
                if !Task.isCancelled {
                    enqueueNext()
                }
            }
        }

        if let layoutKey, !Task.isCancelled, measuredByID.count == items.count {
            let ordered = items.compactMap { measuredByID[$0.id] }
            if ordered.count == items.count {
                diskCache.insert(ordered, for: layoutKey)
            }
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

    nonisolated func cachedThumbnail(for item: ViewerItem, maxPixelSize: Int) -> CGImage? {
        let size = Self.thumbnailPixelSize(maxPixelSize)
        return thumbnailCache.image(for: "\(item.thumbnailKey)#\(size)")
    }

    nonisolated func cachedNetworkPreview(for item: ViewerItem, maxPixelSize: Int) -> Preview? {
        let size = Self.thumbnailPixelSize(maxPixelSize)
        let key = "\(item.thumbnailKey)#\(size)"
        if let cached = thumbnailCache.image(for: key) {
            return Preview(image: cached, isFinal: true)
        }
        if let preview = thumbnailCache.image(for: key + "#preview") {
            return Preview(image: preview, isFinal: false)
        }
        return nil
    }

    nonisolated func prioritizeThumbnail(for item: ViewerItem, maxPixelSize: Int) {
        let size = Self.thumbnailPixelSize(maxPixelSize)
        decodePool.prioritize(key: "\(item.thumbnailKey)#\(size)")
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

    nonisolated func thumbnail(
        for item: ViewerItem,
        maxPixelSize: Int,
        highPriority: Bool = false
    ) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let preferHDR = preferHDRProvider()
        let size = Self.thumbnailPixelSize(maxPixelSize)
        let key = "\(item.thumbnailKey)#\(size)"
        if let cached = thumbnailCache.image(for: key) { return cached }

        // Equal requests share one in-flight operation on a dedicated bounded queue
        // so blocking ImageIO/budget work never stalls Swift's cooperative thread pool.
        return await decodePool.thumbnail(
            for: item,
            size: size,
            key: key,
            preferHDR: preferHDR,
            highPriority: highPriority,
            cache: thumbnailCache,
            aspectRatioStore: aspectRatioStore,
            diskCache: item.thumbnailVersion == nil ? nil : diskCache
        )
    }

    nonisolated fileprivate static func readAspectRatio(from url: URL) -> CGFloat? {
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

private final class AspectRatioStore: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private let storage: MemoryBudgetCache<String, CGFloat>
    private var generation: UInt64 = 0

    init(maxEntries: Int) {
        self.storage = MemoryBudgetCache(maxBytes: maxEntries, maxCount: maxEntries)
    }

    var count: Int {
        lock.withLock { storage.count }
    }

    var currentGeneration: UInt64 {
        lock.withLock { generation }
    }

    func value(forKey key: String) -> CGFloat? {
        lock.withLock { storage.value(forKey: key) }
    }

    func peekValue(forKey key: String) -> CGFloat? {
        lock.withLock { storage.peekValue(forKey: key) }
    }

    func snapshot(for items: [ViewerItem]) -> (ratios: [String: CGFloat], missing: [ViewerItem], generation: UInt64) {
        lock.withLock {
            var ratios: [String: CGFloat] = [:]
            ratios.reserveCapacity(items.count)
            var missing: [ViewerItem] = []
            for item in items {
                if let cached = storage.value(forKey: item.thumbnailKey) {
                    ratios[item.id] = cached
                } else {
                    missing.append(item)
                }
            }
            return (ratios, missing, generation)
        }
    }

    func insert(_ ratio: CGFloat, forKey key: String, ifGeneration expectedGeneration: UInt64? = nil) {
        lock.withLock {
            if let expectedGeneration, generation != expectedGeneration { return }
            storage.insert(ratio, forKey: key, cost: 1)
        }
    }

    func clear() {
        lock.withLock {
            generation &+= 1
            storage.removeAll()
        }
    }
}

/// Reads local image headers on a bounded `OperationQueue` so large folder
/// aspect-ratio scans run in parallel without blocking Swift's cooperative pool.
private final class AspectRatioReadPool: @unchecked Sendable {
    private final class State: @unchecked Sendable {
        var continuation: CheckedContinuation<CGFloat?, Never>?
        var isCompleted = false
        var result: CGFloat?
    }

    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "photonic.waterfall.aspect-ratio"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 6
        return queue
    }()
    private let lock = OSAllocatedUnfairLock()
    private var activeStates: [ObjectIdentifier: State] = [:]

    func cancelAll() {
        let continuations: [CheckedContinuation<CGFloat?, Never>] = lock.withLock {
            let states = Array(activeStates.values)
            activeStates.removeAll()
            var conts: [CheckedContinuation<CGFloat?, Never>] = []
            for state in states where !state.isCompleted {
                state.isCompleted = true
                if let cont = state.continuation {
                    state.continuation = nil
                    conts.append(cont)
                }
            }
            return conts
        }
        queue.cancelAllOperations()
        for continuation in continuations {
            continuation.resume(returning: nil)
        }
    }

    func readAspectRatio(for url: URL) async -> CGFloat? {
        guard !Task.isCancelled else { return nil }
        let state = State()
        let stateID = ObjectIdentifier(state)
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            let ratio: CGFloat? = (operation?.isCancelled == true)
                ? nil
                : WaterfallImageLoader.readAspectRatio(from: url)
            self?.complete(state: state, id: stateID, result: operation?.isCancelled == true ? nil : ratio)
        }

        lock.withLock {
            activeStates[stateID] = state
        }
        queue.addOperation(operation)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: (resume: Bool, value: CGFloat?) = lock.withLock {
                    if Task.isCancelled {
                        state.isCompleted = true
                        activeStates.removeValue(forKey: stateID)
                        return (true, nil)
                    }
                    if state.isCompleted {
                        activeStates.removeValue(forKey: stateID)
                        return (true, state.result)
                    }
                    state.continuation = continuation
                    return (false, nil)
                }
                if immediate.resume {
                    if Task.isCancelled { operation.cancel() }
                    continuation.resume(returning: immediate.value)
                }
            }
        } onCancel: {
            operation.cancel()
            let cont: CheckedContinuation<CGFloat?, Never>? = lock.withLock {
                activeStates.removeValue(forKey: stateID)
                guard !state.isCompleted else { return nil }
                state.isCompleted = true
                let saved = state.continuation
                state.continuation = nil
                return saved
            }
            cont?.resume(returning: nil)
        }
    }

    private func complete(state: State, id: ObjectIdentifier, result: CGFloat?) {
        let cont: CheckedContinuation<CGFloat?, Never>? = lock.withLock {
            activeStates.removeValue(forKey: id)
            guard !state.isCompleted else { return nil }
            state.isCompleted = true
            state.result = result
            let saved = state.continuation
            state.continuation = nil
            return saved
        }
        cont?.resume(returning: result)
    }
}

// Strict byte-budgeted LRU cache guarded by a lock; CGImage values are immutable.
private final class ThumbnailCache: @unchecked Sendable {
    /// Sized to hold several full Retina viewports of waterfall tiles in RAM
    /// (128 MiB...384 MiB) so scrolling back and forth hits memory in nanoseconds
    /// without re-decoding; freed completely when leaving Waterfall or closing.
    private static var defaultMaxBytes: Int {
        let physical = Int(clamping: ProcessInfo.processInfo.physicalMemory)
        return min(max(physical / 32, 128 * 1024 * 1024), 384 * 1024 * 1024)
    }

    private let lock = OSAllocatedUnfairLock()
    private let storage = MemoryBudgetCache<String, CGImage>(
        maxBytes: ThumbnailCache.defaultMaxBytes,
        maxCount: 600
    )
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
            self.handleMemoryPressure(critical: source.data.contains(.critical))
        }
        source.resume()
    }

    deinit {
        memoryPressureSource.cancel()
    }

    func handleMemoryPressure(critical: Bool) {
        lock.withLock {
            if critical {
                generation &+= 1
                storage.removeAll()
            } else {
                storage.trim(toBytes: storage.maxBytes / 2)
            }
        }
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

/// Runs waterfall thumbnail decodes on a dedicated bounded `OperationQueue`
/// (never blocking Swift's cooperative thread pool), deduplicating concurrent
/// requests for the same key, prioritizing on-screen tiles ahead of overscan
/// prefetches, and cancelling queued/waiting work immediately when tiles scroll offscreen.
private final class ThumbnailDecodePool: @unchecked Sendable {
    // All mutable properties are guarded by `ThumbnailDecodePool.lock`.
    private final class InFlight: @unchecked Sendable {
        let operation: BlockOperation
        var waiters: [UUID: CheckedContinuation<CGImage?, Never>] = [:]
        var cancelledWaiters: Set<UUID> = []
        var pendingRegistrations = 0
        var isFinished = false
        var result: CGImage?

        init(operation: BlockOperation) {
            self.operation = operation
        }
    }

    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "photonic.waterfall.thumbnail"
        queue.qualityOfService = .userInitiated
        let cores = ProcessInfo.processInfo.activeProcessorCount
        queue.maxConcurrentOperationCount = min(max(cores / 2, 4), 6)
        return queue
    }()
    private let lock = OSAllocatedUnfairLock()
    private var inFlight: [String: InFlight] = [:]

    func cancelAll() {
        let (ops, continuations): ([BlockOperation], [CheckedContinuation<CGImage?, Never>]) = lock.withLock {
            let loads = Array(inFlight.values)
            inFlight.removeAll()
            var ops: [BlockOperation] = []
            var conts: [CheckedContinuation<CGImage?, Never>] = []
            for load in loads {
                load.isFinished = true
                load.result = nil
                ops.append(load.operation)
                conts.append(contentsOf: load.waiters.values)
                load.waiters.removeAll()
            }
            return (ops, conts)
        }
        for op in ops { op.cancel() }
        queue.cancelAllOperations()
        if !ops.isEmpty {
            DecodeMemoryBudget.shared.wakeWaiters()
        }
        for continuation in continuations {
            continuation.resume(returning: nil)
        }
    }

    func prioritize(key: String) {
        let op: BlockOperation? = lock.withLock {
            guard let existing = inFlight[key], !existing.isFinished else { return nil }
            return existing.operation
        }
        if let op, op.queuePriority.rawValue < Operation.QueuePriority.high.rawValue {
            op.queuePriority = .high
        }
    }

    func thumbnail(
        for item: ViewerItem,
        size: Int,
        key: String,
        preferHDR: Bool,
        highPriority: Bool,
        cache: ThumbnailCache,
        aspectRatioStore: AspectRatioStore,
        diskCache: NetworkThumbnailDiskCache?
    ) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let cached = cache.image(for: key) { return cached }

        let waiterID = UUID()
        let generation = cache.currentGeneration
        let aspectGeneration = aspectRatioStore.currentGeneration
        let (load, operationToEnqueue, promoteExisting): (InFlight, BlockOperation?, Bool) = lock.withLock {
            if let existing = inFlight[key], !existing.isFinished {
                existing.pendingRegistrations += 1
                return (existing, nil, highPriority)
            }
            let operation = BlockOperation()
            operation.queuePriority = highPriority ? .high : .normal
            let created = InFlight(operation: operation)
            created.pendingRegistrations = 1
            inFlight[key] = created
            operation.addExecutionBlock { [weak self, weak operation, weak created] in
                guard let self, let operation, let created else { return }
                let image = Self.decode(
                    item: item,
                    size: size,
                    key: key,
                    preferHDR: preferHDR,
                    generation: generation,
                    aspectGeneration: aspectGeneration,
                    cache: cache,
                    aspectRatioStore: aspectRatioStore,
                    diskCache: diskCache,
                    operation: operation
                )
                self.finish(created, key: key, image: operation.isCancelled ? nil : image)
            }
            return (created, operation, false)
        }

        if promoteExisting, load.operation.queuePriority.rawValue < Operation.QueuePriority.high.rawValue {
            load.operation.queuePriority = .high
        }
        if let operationToEnqueue {
            queue.addOperation(operationToEnqueue)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: (shouldResume: Bool, value: CGImage?) = lock.withLock {
                    if load.cancelledWaiters.remove(waiterID) != nil {
                        return (true, nil)
                    }
                    load.pendingRegistrations = max(0, load.pendingRegistrations - 1)
                    if load.isFinished {
                        return (true, load.result)
                    }
                    load.waiters[waiterID] = continuation
                    return (false, nil)
                }
                if immediate.shouldResume {
                    continuation.resume(returning: immediate.value)
                }
            }
        } onCancel: {
            let (cancelledContinuation, shouldCancelOperation): (CheckedContinuation<CGImage?, Never>?, Bool) = lock.withLock {
                if let continuation = load.waiters.removeValue(forKey: waiterID) {
                    let cancelOp = load.waiters.isEmpty && load.pendingRegistrations == 0 && !load.isFinished
                    if cancelOp {
                        load.isFinished = true
                        load.result = nil
                        if inFlight[key] === load { inFlight.removeValue(forKey: key) }
                    }
                    return (continuation, cancelOp)
                }
                guard !load.isFinished else { return (nil, false) }
                if load.cancelledWaiters.insert(waiterID).inserted {
                    load.pendingRegistrations = max(0, load.pendingRegistrations - 1)
                }
                let cancelOp = load.waiters.isEmpty && load.pendingRegistrations == 0
                if cancelOp {
                    load.isFinished = true
                    load.result = nil
                    if inFlight[key] === load { inFlight.removeValue(forKey: key) }
                }
                return (nil, cancelOp)
            }
            if shouldCancelOperation {
                load.operation.cancel()
                DecodeMemoryBudget.shared.wakeWaiters()
            }
            cancelledContinuation?.resume(returning: nil)
        }
    }

    private func finish(_ load: InFlight, key: String, image: CGImage?) {
        let continuations: [CheckedContinuation<CGImage?, Never>] = lock.withLock {
            guard !load.isFinished else { return [] }
            load.isFinished = true
            load.result = image
            if inFlight[key] === load {
                inFlight.removeValue(forKey: key)
            }
            let waiters = Array(load.waiters.values)
            load.waiters.removeAll()
            return waiters
        }
        for continuation in continuations {
            continuation.resume(returning: image)
        }
    }

    private static func decode(
        item: ViewerItem,
        size: Int,
        key: String,
        preferHDR: Bool,
        generation: UInt64,
        aspectGeneration: UInt64,
        cache: ThumbnailCache,
        aspectRatioStore: AspectRatioStore,
        diskCache: NetworkThumbnailDiskCache?,
        operation: BlockOperation
    ) -> CGImage? {
        guard !operation.isCancelled else { return nil }
        if let cached = cache.image(for: key) { return cached }
        if let saved = diskCache?.image(for: key) {
            guard !operation.isCancelled else { return nil }
            cache.insert(saved, for: key, ifGeneration: generation)
            return saved
        }
        guard let image = makeThumbnail(
            for: item,
            maxPixelSize: size,
            preferHDR: preferHDR,
            aspectGeneration: aspectGeneration,
            aspectRatioStore: aspectRatioStore,
            isCancelled: { operation.isCancelled }
        ), !operation.isCancelled else {
            return nil
        }
        cache.insert(image, for: key, ifGeneration: generation)
        if !PhotoLoader.isHDRImage(image) {
            diskCache?.insert(image, for: key)
        }
        return image
    }

    private static func makeThumbnail(
        for item: ViewerItem,
        maxPixelSize: Int,
        preferHDR: Bool,
        aspectGeneration: UInt64,
        aspectRatioStore: AspectRatioStore,
        isCancelled: () -> Bool
    ) -> CGImage? {
        autoreleasepool {
            guard !isCancelled() else { return nil }
            let source: CGImageSource?
            if item.isNetworkFile {
                source = PhotoLoader.makeImageSource(for: item.url, isCancelled: isCancelled)
            } else {
                source = CGImageSourceCreateWithURL(item.url as CFURL, [
                    kCGImageSourceShouldCache: false
                ] as CFDictionary)
            }
            guard let source, !isCancelled() else { return nil }

            if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = properties[kCGImagePropertyPixelWidth] as? Int,
               let height = properties[kCGImagePropertyPixelHeight] as? Int,
               width > 0, height > 0 {
                let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
                if aspectRatioStore.peekValue(forKey: item.thumbnailKey) == nil {
                    let ratio = (5...8).contains(orientation)
                        ? CGFloat(Double(height) / Double(width))
                        : CGFloat(Double(width) / Double(height))
                    aspectRatioStore.insert(ratio, forKey: item.thumbnailKey, ifGeneration: aspectGeneration)
                }
                let sourceDepth = properties[kCGImagePropertyDepth] as? Int ?? 8
                let targetMax = min(max(width, height), maxPixelSize)
                if let image = PhotoLoader.decodeScaledBitmap(
                    from: source,
                    rawWidth: width,
                    rawHeight: height,
                    orientation: orientation,
                    maxPixelSize: targetMax,
                    preferHDR: preferHDR,
                    allowFullResolutionGainMapFallback: false,
                    highQualityResampling: false,
                    sourceDepth: sourceDepth,
                    isCancelled: isCancelled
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
            guard !isCancelled() else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
    }
}
