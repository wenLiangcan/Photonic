import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Photonic

@Suite("Memory management regressions")
struct MemoryManagementTests {
    private static func writeJPEG(width: Int, height: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return url
    }

    @Test func wholeFileReadsDoNotDoubleAtExactCapacityAndGrowWhenNeeded() throws {
        let page = Int(getpagesize())
        for size in [1, page - 1, page, page * 3, 256 * 1024, 256 * 1024 + 1, 512 * 1024] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).bin")
            defer { try? FileManager.default.removeItem(at: url) }
            let bytes = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
            try Data(bytes).write(to: url)

            // Exact expectedSize (and expectedSize == 0, which fstats) must never grow.
            for expected in [0, size] {
                var growthCount = 0
                let data = try #require(PhotoLoader.readCancellableData(
                    url,
                    expectedSize: expected,
                    isCancelled: { false },
                    onGrow: { growthCount += 1 }
                ))
                #expect(data.count == size)
                #expect(data == Data(bytes))
                #expect(growthCount == 0)
            }

            // Underestimated expectedSize below the chunk/page boundary still reads cleanly.
            var growthCount = 0
            let data = try #require(PhotoLoader.readCancellableData(
                url,
                expectedSize: max(1, size - 1),
                isCancelled: { false },
                onGrow: { growthCount += 1 }
            ))
            #expect(data.count == size)
            #expect(data == Data(bytes))
            if size == 256 * 1024 + 1 {
                #expect(growthCount == 1)
            }
        }
    }

    @Test func decodeBudgetAdmitsWithinLimitUpdatesAndSerializesOversizedRequests() throws {
        let budget = DecodeMemoryBudget(limitBytes: 100)
        let first = try #require(budget.reserve(60))
        #expect(budget.reservedBytes == 60)

        // Does not fit beside the first reservation: a cancelled wait returns nil.
        #expect(budget.reserve(60, isCancelled: { true }) == nil)
        #expect(budget.reservedBytes == 60)

        // Shrinking via update lowers reservedBytes so a 60-byte request now fits.
        first.update(to: 30)
        #expect(budget.reservedBytes == 30)
        let second = try #require(budget.reserve(60))
        #expect(budget.reservedBytes == 90)
        second.release()

        first.release()
        first.release()
        #expect(budget.reservedBytes == 0)
        #expect(budget.activeReservationCount == 0)

        // A request larger than the whole budget is admitted when alone.
        let giant = try #require(budget.reserve(500))
        #expect(budget.reservedBytes == 500)
        giant.grow(to: 700)
        #expect(budget.reservedBytes == 700)
        giant.release()
        #expect(budget.reservedBytes == 0)
    }

    @Test func decodeBudgetWakesWaiterWhenMemoryIsReleasedOrShrunk() async throws {
        let budget = DecodeMemoryBudget(limitBytes: 100)
        let holder = try #require(budget.reserve(80))
        let waiter = Task.detached { () -> Bool in
            guard let reservation = budget.reserve(50) else { return false }
            reservation.release()
            return true
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(budget.reservedBytes == 80)
        holder.update(to: 40)
        #expect(await waiter.value)
        holder.release()
        #expect(budget.reservedBytes == 0)
    }

    @Test func decodeBudgetAdmitsSmallRequestsWithoutHeadOfLineBlocking() async throws {
        let budget = DecodeMemoryBudget(limitBytes: 100)
        let active = try #require(budget.reserve(60))
        // A 70-byte decode cannot fit beside 60 bytes and queues at the head.
        let largeWaiter = Task.detached { () -> Bool in
            guard let reservation = budget.reserve(70) else { return false }
            reservation.release()
            return true
        }
        try await Task.sleep(for: .milliseconds(40))
        // A small 20-byte thumbnail fits in the remaining 40 bytes immediately
        // instead of stalling behind the queued 70-byte decode.
        let small = try #require(budget.reserve(20, isCancelled: { false }))
        #expect(budget.reservedBytes == 80)
        small.release()
        active.release()
        #expect(await largeWaiter.value)
        #expect(budget.reservedBytes == 0)
    }

    @Test func concurrentDecodesRespectSharedDecodeMemoryBudget() async throws {
        let url = try Self.writeJPEG(width: 2400, height: 1600)
        defer { try? FileManager.default.removeItem(at: url) }

        // Budget smaller than two simultaneous 2400x1600 decodes forces serialization.
        let budget = DecodeMemoryBudget(limitBytes: 40 * 1024 * 1024)
        let results = await withTaskGroup(of: CGImage?.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    guard let source = CGImageSourceCreateWithURL(
                        url as CFURL,
                        [kCGImageSourceShouldCache: false] as CFDictionary
                    ) else { return nil }
                    return PhotoLoader.decodeScaledBitmap(
                        from: source,
                        rawWidth: 2400,
                        rawHeight: 1600,
                        orientation: 6,
                        maxPixelSize: 1200,
                        preferHDR: false,
                        allowSubsampling: false,
                        allowDeepColor: false,
                        budget: budget,
                        isCancelled: { Task.isCancelled }
                    )
                }
            }
            var decoded: [CGImage?] = []
            for await image in group {
                decoded.append(image)
            }
            return decoded
        }

        #expect(results.count == 4)
        for image in results {
            let cg = try #require(image)
            #expect(cg.width == 800)
            #expect(cg.height == 1200)
        }
        #expect(budget.reservedBytes == 0)
        #expect(budget.activeReservationCount == 0)
    }

    @Test func transientEstimateAccountsForSubsamplingScalingAndRotation() {
        let base = PhotoLoader.estimatedTransientDecodeBytes(
            rawWidth: 6000, rawHeight: 4000, subsampleFactor: 1,
            maxPixelSize: 6000, bytesPerPixel: 4, orientation: 1
        )
        #expect(base == 6000 * 4000 * 4 * 2)
        let subsampled = PhotoLoader.estimatedTransientDecodeBytes(
            rawWidth: 6000, rawHeight: 4000, subsampleFactor: 2,
            maxPixelSize: 3000, bytesPerPixel: 4, orientation: 1
        )
        #expect(subsampled == base / 4)
        let rotated = PhotoLoader.estimatedTransientDecodeBytes(
            rawWidth: 6000, rawHeight: 4000, subsampleFactor: 1,
            maxPixelSize: 6000, bytesPerPixel: 4, orientation: 5
        )
        #expect(rotated == base + 6000 * 4000 * 4 * 2)
    }

    @Test @MainActor func criticalPressureDuringLoadsDoesNotRepopulateCaches() async throws {
        let url = try Self.writeJPEG(width: 2400, height: 1600)
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = ImageCache(monitorMemoryPressure: false)

        let previewLoad = Task { @MainActor in await cache.loadPreview(for: url, priority: .high) }
        let detailLoad = Task { @MainActor in await cache.loadDetailPhoto(for: url, maxPixelSize: 2400) }
        while !cache.hasInFlightLoads {
            await Task.yield()
        }
        // Neither load can finish until the main actor is free, so this purge
        // is guaranteed to land while both are still in flight.
        cache.handleMemoryPressure(critical: true)

        let preview = await previewLoad.value
        let detail = await detailLoad.value
        #expect(preview != nil)
        #expect(detail != nil)
        #expect(cache.memoryUsageBytes == 0)
        #expect(cache.cachedPreview(for: url) == nil)
        #expect(cache.cachedDetailPhoto(for: url) == nil)

        // Loads started after the purge cache normally again.
        _ = await cache.loadPreview(for: url, priority: .high)
        #expect(cache.memoryUsageBytes > 0)
    }

    @Test @MainActor func warningPressureDuringDetailLoadDoesNotRepopulateFullCache() async throws {
        let url = try Self.writeJPEG(width: 2400, height: 1600)
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = ImageCache(monitorMemoryPressure: false)

        let detailLoad = Task { @MainActor in await cache.loadDetailPhoto(for: url, maxPixelSize: 2400) }
        while !cache.hasInFlightLoads {
            await Task.yield()
        }
        cache.handleMemoryPressure(critical: false)

        let detail = await detailLoad.value
        #expect(detail != nil)
        #expect(cache.fullCacheBytes == 0)
        #expect(cache.cachedDetailPhoto(for: url) == nil)
    }

    @Test @MainActor func compactDetailRequestReplacesOversizedCachedBitmap() async throws {
        let url = try Self.writeJPEG(width: 6000, height: 4000)
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = ImageCache(monitorMemoryPressure: false)

        let full = try #require(await cache.loadDetailPhoto(for: url, maxPixelSize: 8192))
        #expect(full.decodedMaxPixelSize == 6000)
        #expect(full.isOversized(for: 1800))
        #expect(full.isOversized(for: 3351))

        // Without preferCompact the larger cached bitmap is reused.
        let reused = try #require(await cache.loadDetailPhoto(for: url, maxPixelSize: 1800))
        #expect(reused.decodedMaxPixelSize == 6000)

        let compact = try #require(await cache.loadDetailPhoto(for: url, maxPixelSize: 1800, preferCompact: true))
        #expect(compact.decodedMaxPixelSize == 1800)
        #expect(cache.cachedDetailPhoto(for: url)?.decodedMaxPixelSize == 1800)
        #expect(cache.fullCacheBytes < full.bitmapBytes)
    }

    @Test func oversizedRuleCoversLargeDisplayCompactionAndIgnoresZoomAndPreviews() {
        #expect(ImageCache.isOversized(decodedMaxPixelSize: 12_288, for: 2880))
        #expect(ImageCache.isOversized(decodedMaxPixelSize: 6000, for: 3351))
        #expect(!ImageCache.isOversized(decodedMaxPixelSize: 4000, for: 2880))
        #expect(!ImageCache.isOversized(decodedMaxPixelSize: 12_288, for: ImageCache.zoomDetailPixelSize))
        #expect(!ImageCache.isOversized(decodedMaxPixelSize: 2048, for: 600))
    }

    @Test func waterfallAspectRatioCacheIsCappedAcrossFolders() async throws {
        let urls = try (0..<5).map { _ in try Self.writeJPEG(width: 30, height: 20) }
        defer { urls.forEach { try? FileManager.default.removeItem(at: $0) } }
        let loader = WaterfallImageLoader(maxAspectRatioEntries: 2)

        let firstFolder = urls.prefix(3).map { ViewerItem(url: $0) }
        let firstRatios = await loader.aspectRatios(for: Array(firstFolder))
        #expect(firstRatios.count == 3)
        #expect(await loader.aspectRatioCacheCount == 2)

        let secondFolder = urls.suffix(2).map { ViewerItem(url: $0) }
        let secondRatios = await loader.aspectRatios(for: Array(secondFolder))
        #expect(secondRatios.count == 2)
        #expect(await loader.aspectRatioCacheCount == 2)
    }

    @Test func metadataClearedDuringInFlightReadIsNotRepopulated() async throws {
        let url = try Self.writeJPEG(width: 40, height: 30)
        defer { try? FileManager.default.removeItem(at: url) }

        let (enteredStream, enteredContinuation) = AsyncStream.makeStream(of: Void.self)
        var enteredIterator = enteredStream.makeAsyncIterator()
        let proceed = DispatchSemaphore(value: 0)
        let loader = ImageMetadataLoader { _ in
            enteredContinuation.yield(())
            proceed.wait()
            return PhotoMetadata(rows: [.init(label: "Test", value: "1")], location: nil)
        }

        let readTask = Task { await loader.metadata(for: url) }
        _ = await enteredIterator.next()
        // Simulate closing the last image while metadata read is in flight.
        loader.clear()
        proceed.signal()

        let result = await readTask.value
        #expect(result.rows.count == 1)
        #expect(loader.cachedMetadata(for: url) == nil)

        // Cancelled task must also not repopulate the cache.
        let cancelledTask = Task { await loader.metadata(for: url) }
        _ = await enteredIterator.next()
        cancelledTask.cancel()
        proceed.signal()
        _ = await cancelledTask.value
        #expect(loader.cachedMetadata(for: url) == nil)
    }

    @Test @MainActor func switchingOneWindowToWaterfallPreservesSiblingDetailLoads() async throws {
        let urlA = try Self.writeJPEG(width: 2400, height: 1600)
        let urlB = try Self.writeJPEG(width: 1200, height: 800)
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        let cache = ImageCache(monitorMemoryPressure: false)
        let loader = WaterfallImageLoader()
        let first = ViewerStore(imageCache: cache, waterfallLoader: loader, releasesCachesWithoutWindow: true)
        let second = ViewerStore(imageCache: cache, waterfallLoader: loader, releasesCachesWithoutWindow: true)
        first.open(urls: [urlA])
        second.open(urls: [urlB])

        let pendingDetail = Task { @MainActor in
            await cache.loadDetailPhoto(for: urlA, maxPixelSize: 2400)
        }
        while !cache.hasInFlightLoads {
            await Task.yield()
        }

        // Switching the second window to waterfall must not cancel the first window's detail load.
        second.setViewMode(.waterfall)
        let loaded = await pendingDetail.value
        #expect(loaded != nil)
        #expect(cache.cachedDetailPhoto(for: urlA) != nil)

        // Switching the remaining single-mode window to waterfall trims fullCache.
        first.setViewMode(.waterfall)
        #expect(cache.fullCacheBytes == 0)

        first.closeImage()
        second.closeImage()
    }
}
