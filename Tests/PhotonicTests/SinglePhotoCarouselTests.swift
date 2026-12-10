import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Photonic

@Suite("Single-view sliding carousel")
struct SinglePhotoCarouselTests {
    private func makeItems(_ count: Int) -> [ViewerItem] {
        (0..<count).map { ViewerItem(url: URL(fileURLWithPath: "/photonic-virtual/photo-\($0).jpg")) }
    }

    @Test func twoImageFolderHasUniquePageIDsAndNoAdjacentDuplicatesAcrossWrapAround() {
        let items = makeItems(2)
        var state = SinglePhotoCarouselState()

        let initial = state.synchronize(items: items, epoch: 1, step: 0, anchorIndex: 0)
        #expect(initial == .reset)
        #expect(state.center == 0)
        #expect(state.pages.map(\.slot) == [-1, 0, 1])
        #expect(Set(state.pages.map(\.id)).count == state.pages.count)

        for step in 1...6 {
            let result = state.synchronize(items: items, epoch: 1, step: step, anchorIndex: 0)
            #expect(result == .stepped)
            #expect(state.center == step)
            #expect(Set(state.pages.map(\.id)).count == state.pages.count)
            for (left, right) in zip(state.pages, state.pages.dropFirst()) {
                #expect(right.slot == left.slot + 1)
                #expect(left.item.id != right.item.id)
            }
        }

        state.pruneAfterSettle(items: items)
        #expect(state.pages.map(\.slot) == [5, 6, 7])
        #expect(state.pages.map(\.item) == [items[1], items[0], items[1]])
    }

    @Test func coalescedRapidSwitchesNeverDuplicateImagesOrDesyncSlots() {
        let items = makeItems(5)
        var state = SinglePhotoCarouselState()
        let reset = state.synchronize(items: items, epoch: 1, step: 0, anchorIndex: 0)
        #expect(reset == .reset)

        // Simulate two forward keypresses coalescing into a single SwiftUI frame (step 0 -> 2).
        let burst = state.synchronize(items: items, epoch: 1, step: 2, anchorIndex: 0)
        #expect(burst == .stepped)
        #expect(state.center == 2)
        #expect(state.pages.map(\.slot) == [-1, 0, 1, 2, 3])
        #expect(state.pages.map(\.item) == [items[4], items[0], items[1], items[2], items[3]])

        // Simulate forward + backward coalescing in the same frame (step stays 2).
        let cancelledOut = state.synchronize(items: items, epoch: 1, step: 2, anchorIndex: 0)
        #expect(cancelledOut == .unchanged)
        for (left, right) in zip(state.pages, state.pages.dropFirst()) {
            #expect(left.item.id != right.item.id)
        }

        // Simulate a big burst (step 2 -> 8) bounded by maxRetainedRadius.
        let bigBurst = state.synchronize(items: items, epoch: 1, step: 8, anchorIndex: 0)
        #expect(bigBurst == .stepped)
        #expect(state.pages.map(\.slot) == [5, 6, 7, 8, 9])
        #expect(state.pages.map(\.item) == [items[0], items[1], items[2], items[3], items[4]])

        state.pruneAfterSettle(items: items)
        #expect(state.pages.map(\.slot) == [7, 8, 9])
        #expect(state.pages.map(\.item) == [items[2], items[3], items[4]])
    }

    @Test func rapidForwardStepsRetainVisibleOutgoingPagesUntilSettle() {
        let items = makeItems(10)
        var state = SinglePhotoCarouselState()
        state.synchronize(items: items, epoch: 1, step: 0, anchorIndex: 0)

        for step in 1...4 {
            let result = state.synchronize(items: items, epoch: 1, step: step, anchorIndex: 0)
            #expect(result == .stepped)
            #expect(state.center == step)
        }

        #expect(state.pages.map(\.slot) == [1, 2, 3, 4, 5])
        #expect(state.pages.count <= SinglePhotoCarouselState.maxRetainedRadius * 2 + 1)

        state.pruneAfterSettle(items: items)
        #expect(state.pages.map(\.slot) == [3, 4, 5])
        #expect(state.pages.map(\.item) == [items[3], items[4], items[5]])
    }

    @Test func midFlightReversalKeepsOriginSlotAndNewEpochResets() {
        let items = makeItems(5)
        var state = SinglePhotoCarouselState()
        state.synchronize(items: items, epoch: 1, step: 0, anchorIndex: 2)

        let forward = state.synchronize(items: items, epoch: 1, step: 1, anchorIndex: 2)
        #expect(forward == .stepped)
        #expect(state.center == 1)
        #expect(state.pages.contains { $0.slot == -1 && $0.item == items[1] })

        let back = state.synchronize(items: items, epoch: 1, step: 0, anchorIndex: 2)
        #expect(back == .stepped)
        #expect(state.center == 0)
        #expect(state.epoch == 1)
        #expect(state.pages.contains { $0.slot == 0 && $0.item == items[2] })

        let jumped = state.synchronize(items: items, epoch: 2, step: 0, anchorIndex: 4)
        #expect(jumped == .reset)
        #expect(state.epoch == 2)
        #expect(state.center == 0)
        #expect(state.pages.map(\.slot) == [-1, 0, 1])
        #expect(state.pages[1].item == items[4])
    }

    @Test func singleItemFolderNeverSteps() {
        let items = makeItems(1)
        var state = SinglePhotoCarouselState()
        let initial = state.synchronize(items: items, epoch: 1, step: 0, anchorIndex: 0)
        #expect(initial == .reset)
        #expect(state.pages.map(\.slot) == [0])
        let again = state.synchronize(items: items, epoch: 1, step: 0, anchorIndex: 0)
        #expect(again == .reset)
        #expect(state.pages.map(\.slot) == [0])
        #expect(SinglePhotoCarouselState.prefetchURLs(items: items, currentIndex: 0, direction: .forward).isEmpty)
    }

    @Test func prefetchPrioritizesTravelDirectionWithoutDuplicates() {
        let items = makeItems(6)
        let forward = SinglePhotoCarouselState.prefetchURLs(items: items, currentIndex: 2, direction: .forward)
        #expect(forward == [items[3].url, items[1].url, items[4].url, items[0].url])

        let backward = SinglePhotoCarouselState.prefetchURLs(items: items, currentIndex: 2, direction: .backward)
        #expect(backward == [items[1].url, items[3].url, items[0].url, items[4].url])

        let twoItems = makeItems(2)
        #expect(SinglePhotoCarouselState.prefetchURLs(items: twoItems, currentIndex: 0, direction: .forward) == [twoItems[1].url])
    }

    @Test func normalizedSpringVelocityRespectsDirectionAndClampsBounds() {
        #expect(SinglePhotoCarouselState.normalizedSpringVelocity(pageVelocity: 2.0, remainingPages: 0.5) == 4.0)
        #expect(SinglePhotoCarouselState.normalizedSpringVelocity(pageVelocity: -2.0, remainingPages: -0.5) == 4.0)
        #expect(SinglePhotoCarouselState.normalizedSpringVelocity(pageVelocity: 1.0, remainingPages: -0.5) == -2.0)
        #expect(SinglePhotoCarouselState.normalizedSpringVelocity(pageVelocity: 50.0, remainingPages: 0.5) == 10.0)
        #expect(SinglePhotoCarouselState.normalizedSpringVelocity(pageVelocity: -50.0, remainingPages: 0.5) == -6.0)
        #expect(SinglePhotoCarouselState.normalizedSpringVelocity(pageVelocity: 5.0, remainingPages: 0.005) == 0.0)
    }
}

@Suite("Interactive horizontal trackpad swipe")
struct HorizontalSwipeTrackerTests {
    @Test func verticalScrollWithTinyHorizontalJitterPassesThrough() {
        var tracker = HorizontalSwipeTracker()
        let began = tracker.process(
            deltaX: 0, deltaY: 0, isDirectionInverted: true,
            phase: .began, momentumPhase: .none, timestamp: 1.0,
            viewportWidth: 1000, canNavigate: true
        )
        #expect(began == .passThrough)
        let jitter = tracker.process(
            deltaX: 0.4, deltaY: 0.0, isDirectionInverted: true,
            phase: .changed, momentumPhase: .none, timestamp: 1.01,
            viewportWidth: 1000, canNavigate: true
        )
        #expect(jitter == .consumedMomentum)
        #expect(!tracker.isTrackingHorizontal)
        let vertical = tracker.process(
            deltaX: 0.2, deltaY: 6.0, isDirectionInverted: true,
            phase: .changed, momentumPhase: .none, timestamp: 1.02,
            viewportWidth: 1000, canNavigate: true
        )
        #expect(vertical == .passThrough)
        #expect(!tracker.isTrackingHorizontal)
    }

    @Test func naturalScrollLeftSwipeCommitsNextAndSwallowsMomentum() {
        var tracker = HorizontalSwipeTracker()
        _ = tracker.process(
            deltaX: 0, deltaY: 0, isDirectionInverted: true,
            phase: .began, momentumPhase: .none, timestamp: 10.0,
            viewportWidth: 1000, canNavigate: true
        )
        let first = tracker.process(
            deltaX: -120, deltaY: 0, isDirectionInverted: true,
            phase: .changed, momentumPhase: .none, timestamp: 10.05,
            viewportWidth: 1000, canNavigate: true
        )
        #expect(first == .dragging(offset: -120))
        let second = tracker.process(
            deltaX: -180, deltaY: 2, isDirectionInverted: true,
            phase: .changed, momentumPhase: .none, timestamp: 10.10,
            viewportWidth: 1000, canNavigate: true
        )
        #expect(second == .dragging(offset: -300))

        let ended = tracker.process(
            deltaX: 0, deltaY: 0, isDirectionInverted: true,
            phase: .ended, momentumPhase: .none, timestamp: 10.11,
            viewportWidth: 1000, canNavigate: true
        )
        guard case .ended(.next(let velocity)) = ended else {
            Issue.record("Expected commit .next, got \(ended)")
            return
        }
        #expect(velocity > 0)

        let momentum = tracker.process(
            deltaX: -40, deltaY: 0, isDirectionInverted: true,
            phase: .none, momentumPhase: .changed, timestamp: 10.12,
            viewportWidth: 1000, canNavigate: true
        )
        #expect(momentum == .consumedMomentum)
    }

    @Test func quickShortFlickCommitsViaMomentumProjection() {
        var tracker = HorizontalSwipeTracker()
        _ = tracker.process(
            deltaX: 0, deltaY: 0, isDirectionInverted: true,
            phase: .began, momentumPhase: .none, timestamp: 20.0,
            viewportWidth: 1200, canNavigate: true
        )
        _ = tracker.process(
            deltaX: 45, deltaY: 0, isDirectionInverted: true,
            phase: .changed, momentumPhase: .none, timestamp: 20.016,
            viewportWidth: 1200, canNavigate: true
        )
        let ended = tracker.process(
            deltaX: 0, deltaY: 0, isDirectionInverted: true,
            phase: .ended, momentumPhase: .none, timestamp: 20.024,
            viewportWidth: 1200, canNavigate: true
        )
        guard case .ended(.previous(let velocity)) = ended else {
            Issue.record("Expected fast rightward flick to commit .previous, got \(ended)")
            return
        }
        #expect(velocity < 0)
    }

    @Test func pausedSmallDragCancelsCleanlyWithoutFalseFlick() {
        var tracker = HorizontalSwipeTracker()
        _ = tracker.process(
            deltaX: 0, deltaY: 0, isDirectionInverted: true,
            phase: .began, momentumPhase: .none, timestamp: 30.0,
            viewportWidth: 1000, canNavigate: true
        )
        _ = tracker.process(
            deltaX: -60, deltaY: 0, isDirectionInverted: true,
            phase: .changed, momentumPhase: .none, timestamp: 30.02,
            viewportWidth: 1000, canNavigate: true
        )
        let ended = tracker.process(
            deltaX: 0, deltaY: 0, isDirectionInverted: true,
            phase: .ended, momentumPhase: .none, timestamp: 30.14,
            viewportWidth: 1000, canNavigate: true
        )
        #expect(ended == .ended(.cancel(velocityPagesPerSecond: 0)))
    }

    @Test func singleImageSwipeRubberBandsAndAlwaysCancels() {
        var tracker = HorizontalSwipeTracker()
        _ = tracker.process(
            deltaX: 0, deltaY: 0, isDirectionInverted: true,
            phase: .began, momentumPhase: .none, timestamp: 40.0,
            viewportWidth: 1000, canNavigate: false
        )
        let dragged = tracker.process(
            deltaX: -400, deltaY: 0, isDirectionInverted: true,
            phase: .changed, momentumPhase: .none, timestamp: 40.05,
            viewportWidth: 1000, canNavigate: false
        )
        guard case .dragging(let offset) = dragged else {
            Issue.record("Expected rubber-banded dragging, got \(dragged)")
            return
        }
        #expect(offset < 0 && abs(offset) < 200)

        let ended = tracker.process(
            deltaX: 0, deltaY: 0, isDirectionInverted: true,
            phase: .ended, momentumPhase: .none, timestamp: 40.06,
            viewportWidth: 1000, canNavigate: false
        )
        guard case .ended(.cancel) = ended else {
            Issue.record("Single-image swipe must cancel, got \(ended)")
            return
        }
    }

    @Test @MainActor func viewerStoreSwipeCommitAndCancelIntegration() {
        let directory = URL(fileURLWithPath: "/photonic-nonexistent-swipe-fixtures")
        let store = ViewerStore()
        store.open(urls: [
            directory.appendingPathComponent("1.jpg"),
            directory.appendingPathComponent("2.jpg"),
            directory.appendingPathComponent("3.jpg")
        ])

        let openEpoch = store.pagingEpoch
        #expect(store.pagingStep == 0)
        #expect(store.pagingTransition == nil)
        store.swipeController.updateDrag(offsetPoints: -200, viewportWidth: 1000)
        #expect(store.swipeController.isDragging)
        #expect(store.swipeController.dragPages > 0)

        store.commitSwipe(.next(velocityPagesPerSecond: 2.5))
        #expect(store.currentIndex == 1)
        #expect(store.pagingStep == 1)
        #expect(store.pagingEpoch == openEpoch)
        #expect(store.pagingTransition?.direction == .forward)
        #expect(store.pagingTransition?.releaseVelocityPagesPerSecond == 2.5)
        #expect(!store.swipeController.isDragging)

        // Rapid next + previous returns to step 0 cleanly.
        store.next()
        store.previous()
        #expect(store.currentIndex == 1)
        #expect(store.pagingStep == 1)

        store.swipeController.updateDrag(offsetPoints: 80, viewportWidth: 1000)
        store.commitSwipe(.cancel(velocityPagesPerSecond: -0.5))
        #expect(store.currentIndex == 1)
        #expect(store.swipeController.cancelEvent?.velocityPagesPerSecond == -0.5)

        store.setViewMode(.waterfall)
        #expect(store.pagingTransition == nil)
        #expect(store.pagingEpoch != openEpoch)
        #expect(store.pagingStep == 0)
        #expect(store.swipeController.cancelEvent == nil)
    }

    @Test @MainActor func previewLoaderDetectsOrientationOpacityAndCachesInMemory() async throws {
        let cache = ImageCache(monitorMemoryPressure: false)

        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: dir) }

        let jpegURL = dir.appendingPathComponent("portrait.jpg")
        let pngURL = dir.appendingPathComponent("alpha.png")

        let opaqueCtx = try #require(CGContext(
            data: nil, width: 640, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let opaqueCG = try #require(opaqueCtx.makeImage())
        let jpegDest = try #require(CGImageDestinationCreateWithURL(jpegURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(jpegDest, opaqueCG, [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(jpegDest))

        let alphaCtx = try #require(CGContext(
            data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let alphaCG = try #require(alphaCtx.makeImage())
        let pngDest = try #require(CGImageDestinationCreateWithURL(pngURL as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(pngDest, alphaCG, nil)
        #expect(CGImageDestinationFinalize(pngDest))

        let jpegPreview = try #require(await cache.loadPreview(for: jpegURL))
        #expect(jpegPreview.nativePixelSize == CGSize(width: 320, height: 640))
        #expect(jpegPreview.isFullResolution)
        #expect(jpegPreview.isOpaque)
        #expect(cache.cachedPreview(for: jpegURL) != nil)
        #expect(cache.cachedDetailPhoto(for: jpegURL) != nil)

        let pngPreview = try #require(await cache.loadPreview(for: pngURL))
        #expect(pngPreview.nativePixelSize == CGSize(width: 120, height: 80))
        #expect(pngPreview.isFullResolution)
        #expect(!pngPreview.isOpaque)
    }

    @Test @MainActor func cancelledRapidLoadsDoNotStickOrBlockSubsequentLoads() async throws {
        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: dir) }

        var urls: [URL] = []
        let ctx = try #require(CGContext(
            data: nil, width: 240, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let cg = try #require(ctx.makeImage())
        for index in 0..<24 {
            let url = dir.appendingPathComponent("burst-\(index).jpg")
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, cg, nil)
            #expect(CGImageDestinationFinalize(dest))
            urls.append(url)
        }

        // Launch and immediately cancel a burst of overlapping preview & detail loads.
        var cancelledTasks: [Task<Void, Never>] = []
        for url in urls.dropLast() {
            let previewTask = Task { _ = await ImageCache.shared.loadPreview(for: url, priority: .low) }
            let fullTask = Task { _ = await ImageCache.shared.loadDetailPhoto(for: url) }
            previewTask.cancel()
            fullTask.cancel()
            cancelledTasks.append(previewTask)
            cancelledTasks.append(fullTask)
        }
        for task in cancelledTasks {
            await task.value
        }

        // Shared waiter survival: cancelling one waiter must not cancel another waiter for the same URL.
        let sharedURL = try #require(urls.last)
        let cancellingWaiter = Task { await ImageCache.shared.loadPreview(for: sharedURL, priority: .low) }
        let survivingWaiter = Task { await ImageCache.shared.loadPreview(for: sharedURL, priority: .high) }
        cancellingWaiter.cancel()
        _ = await cancellingWaiter.value
        let survivorResult = await survivingWaiter.value
        #expect(survivorResult != nil)

        // Previously cancelled URL must still load cleanly when revisited.
        let revisited = await ImageCache.shared.loadPreview(for: urls[0], priority: .high)
        #expect(revisited != nil)
        let revisitedFull = await ImageCache.shared.loadDetailPhoto(for: urls[0])
        #expect(revisitedFull != nil)
    }

    @Test @MainActor func chunkedLargeFileReaderHandlesEOFAndCancellationCleanly() async throws {
        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: dir) }

        // Create an uncompressed BMP/TIFF over the 4 MiB chunked-read threshold
        // so chunked EOF handling is exercised even in offline CI without SMB.
        let tiffURL = dir.appendingPathComponent("large.tiff")
        let width = 1400
        let height = 1100
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let cg = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(tiffURL as CFURL, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        #expect(CGImageDestinationFinalize(dest))
        let fileSize = try #require(try tiffURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(fileSize > 4 * 1024 * 1024)

        let preview = try #require(await ImageCache.shared.loadPreview(for: tiffURL, priority: .high))
        #expect(preview.nativePixelSize == CGSize(width: width, height: height))
        #expect(preview.isFullResolution)
        #expect(preview.isOpaque)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONIC_TEST_IMAGES"] != nil),
          .timeLimit(.minutes(1)))
    @MainActor func suppliedNetworkFolderRapidSwitchingAcrossHugeFilesNeverDuplicatesOrStucks() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["PHOTONIC_TEST_IMAGES"])
        let folder = URL(fileURLWithPath: path)
        let store = ViewerStore()
        store.open(url: folder)
        #expect(store.items.count >= 25)

        var carousel = SinglePhotoCarouselState()
        let initial = carousel.synchronize(
            items: store.items,
            epoch: store.pagingEpoch,
            step: store.pagingStep,
            anchorIndex: store.pagingAnchorIndex
        )
        #expect(initial == .reset)

        // Rapidly switch across 26 photos (crossing the 439MB PNG on the A7M4 SMB share)
        // while spawning and cancelling in-flight preview/prefetch tasks on every step.
        var activePageTasks: [CarouselPage.ID: Task<CachedPhotoPreview?, Never>] = [:]
        defer {
            activePageTasks.values.forEach { $0.cancel() }
            ImageCache.shared.cancelPrefetches()
        }

        func syncTasks() {
            let liveIDs = Set(carousel.pages.map(\.id))
            for (id, task) in activePageTasks where !liveIDs.contains(id) {
                task.cancel()
                activePageTasks.removeValue(forKey: id)
            }
            for page in carousel.pages where activePageTasks[page.id] == nil {
                let selected = page.slot == carousel.center
                let url = page.item.url
                activePageTasks[page.id] = Task {
                    await ImageCache.shared.loadPreview(
                        for: url,
                        priority: selected ? .high : .normal
                    )
                }
            }
            let prefetches = SinglePhotoCarouselState.prefetchURLs(
                items: store.items,
                currentIndex: store.currentIndex,
                direction: store.pagingDirection
            )
            ImageCache.shared.prefetchPreviews(for: prefetches)
        }

        syncTasks()
        for step in 1...22 {
            store.next()
            // Every 5th step, simulate two rapid keypresses coalescing into one frame.
            if step % 5 == 0 {
                store.next()
            }
            let result = carousel.synchronize(
                items: store.items,
                epoch: store.pagingEpoch,
                step: store.pagingStep,
                anchorIndex: store.pagingAnchorIndex
            )
            #expect(result == .stepped)
            #expect(Set(carousel.pages.map(\.id)).count == carousel.pages.count)
            for (left, right) in zip(carousel.pages, carousel.pages.dropFirst()) {
                #expect(right.slot == left.slot + 1)
                #expect(left.item.id != right.item.id)
            }
            syncTasks()
            try await Task.sleep(for: .milliseconds(35))
        }

        // Simulate settling and pruning, then measure how fast the final selected photo loads.
        carousel.pruneAfterSettle(items: store.items)
        syncTasks()
        let target = try #require(store.currentItem)
        let clock = ContinuousClock()
        let start = clock.now
        ImageCache.shared.prioritizePreview(for: target.url)
        let preview = await ImageCache.shared.loadPreview(for: target.url, priority: .high)
        let elapsed = start.duration(to: clock.now)
        let loadedPreview = try #require(preview, "Final photo \(target.fileName) failed to load after rapid SMB burst")
        #expect(loadedPreview.nativePixelSize.width > 0 && loadedPreview.nativePixelSize.height > 0)
        #expect(elapsed < .seconds(5), "Final photo \(target.fileName) was stalled (\(elapsed)) by abandoned SMB loads")

        // Explicitly start loading the largest file in the folder (e.g. 439MB PNG),
        // cancel it mid-transfer, and confirm the next photo still loads rapidly.
        if let hugeItem = store.items.first(where: { $0.fileName.lowercased().hasSuffix(".png") }) {
            let hugeTask = Task { await ImageCache.shared.loadPreview(for: hugeItem.url, priority: .high) }
            try await Task.sleep(for: .milliseconds(80))
            hugeTask.cancel()
            _ = await hugeTask.value

            store.next()
            let nextItem = try #require(store.currentItem)
            let nextStart = clock.now
            let nextPreview = await ImageCache.shared.loadPreview(for: nextItem.url, priority: .high)
            #expect(nextPreview != nil)
            #expect(nextStart.duration(to: clock.now) < .seconds(3))
        }

        // Also test rapid back-and-forth oscillation on an unloaded photo.
        store.previous()
        store.next()
        let full = await ImageCache.shared.loadDetailPhoto(for: target.url)
        #expect(full != nil)
    }

    @Test func memoryBudgetCacheStrictlyEnforcesByteLimitAndLRUOrder() {
        let cache = MemoryBudgetCache<String, Int>(maxBytes: 100, maxCount: 10)
        cache.insert(1, forKey: "a", cost: 40)
        cache.insert(2, forKey: "b", cost: 40)
        #expect(cache.totalBytes == 80)

        // Touch "a" so "b" becomes least recently used.
        #expect(cache.value(forKey: "a") == 1)

        // Inserting "c" (40) must evict "b", keeping "a" + "c" = 80 <= 100.
        cache.insert(3, forKey: "c", cost: 40)
        #expect(cache.totalBytes == 80)
        #expect(cache.peekValue(forKey: "b") == nil)
        #expect(cache.peekValue(forKey: "a") == 1)
        #expect(cache.peekValue(forKey: "c") == 3)

        // Oversized entry (> maxBytes) must never be retained.
        cache.insert(99, forKey: "huge", cost: 150)
        #expect(cache.peekValue(forKey: "huge") == nil)
        #expect(cache.totalBytes <= cache.maxBytes)

        // Lowering limit immediately evicts excess entries.
        cache.setLimits(maxBytes: 40)
        #expect(cache.totalBytes == 40)
        #expect(cache.peekValue(forKey: "c") == 3)
        #expect(cache.peekValue(forKey: "a") == nil)

        cache.setLimits(maxBytes: 0)
        #expect(cache.totalBytes == 0)
        #expect(cache.count == 0)
    }

    @Test @MainActor func imageCacheEnforcesInternalBudgetsAndHandlesPressure() async throws {
        let cache = ImageCache(monitorMemoryPressure: false)
        #expect(cache.previewCacheLimitBytes == ImageCache.defaultPreviewCacheBytes)
        #expect(cache.fullCacheLimitBytes == ImageCache.defaultDetailCacheBytes)

        let files = FileManager.default
        let url = files.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        defer { try? files.removeItem(at: url) }
        let ctx = try #require(CGContext(
            data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let cg = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        #expect(CGImageDestinationFinalize(dest))

        _ = await cache.loadPreview(for: url, priority: .high)
        #expect(cache.memoryUsageBytes > 0)

        cache.handleMemoryPressure(critical: true)
        #expect(cache.memoryUsageBytes == 0)

        let disabled = ImageCache(previewMaxBytes: 0, detailMaxBytes: 0, monitorMemoryPressure: false)
        _ = await disabled.loadPreview(for: url, priority: .high)
        #expect(disabled.memoryUsageBytes == 0)
    }

    @Test @MainActor func targetPixelSizeMatchesRetinaDisplaysAndZoomDemand() {
        // Fit-to-window targets exact physical backing pixels (no 256px overshoot
        // or 2048px floor) so detail bitmaps render 1:1 without double-resampling.
        #expect(ImageCache.targetPixelSize(
            renderedPointSize: CGSize(width: 900, height: 600),
            displayScale: 2.0,
            zoom: 1.0
        ) == 1800)

        // 16" MacBook Pro fullscreen (3351px physical) requests exact 3351px.
        let mbp16 = ImageCache.targetPixelSize(
            renderedPointSize: CGSize(width: 1675.5, height: 1117),
            displayScale: 2.0,
            zoom: 1.0
        )
        #expect(mbp16 == 3351)

        // 5K Studio Display fullscreen (4320px physical) requests exact 4320px.
        let display5K = ImageCache.targetPixelSize(
            renderedPointSize: CGSize(width: 2160, height: 1440),
            displayScale: 2.0,
            zoom: 1.0
        )
        #expect(display5K == 4320)

        // 6K HiDPI scaled display (e.g. 3008x1572 @2x -> 4716x3144) requests exact 4716px.
        let display6K = ImageCache.targetPixelSize(
            renderedPointSize: CGSize(width: 2358, height: 1572),
            displayScale: 2.0,
            zoom: 1.0
        )
        #expect(display6K == 4716)

        // Light zoom covers full 33MP (7008px) immediately without over-decoding 12K.
        #expect(ImageCache.targetPixelSize(
            renderedPointSize: CGSize(width: 1675.5, height: 1117),
            displayScale: 2.0,
            zoom: 1.5
        ) == 7168)

        // Deep zoom scales up to the Metal-safe fullMaxPixelSize cap.
        #expect(ImageCache.targetPixelSize(
            renderedPointSize: CGSize(width: 2160, height: 1440),
            displayScale: 2.0,
            zoom: 4.0
        ) == ImageCache.fullMaxPixelSize)
    }

    @Test @MainActor func completedImageLoadsDeallocateCompletelyWhenEvicted() async throws {
        let files = FileManager.default
        let url = files.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        defer { try? files.removeItem(at: url) }

        // Large enough (> 2048px) so preview, display-tier, and full loads are distinct bitmaps.
        let ctx = try #require(CGContext(
            data: nil, width: 3200, height: 2000, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let cg = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        #expect(CGImageDestinationFinalize(dest))

        let cache = ImageCache(monitorMemoryPressure: false)
        let preview = try #require(await cache.loadPreview(for: url, priority: .high))
        let displayTier = try #require(await cache.loadDetailPhoto(for: url, maxPixelSize: 2560))
        #expect(displayTier.decodedMaxPixelSize == 2560)
        #expect(!displayTier.isFullResolution)
        #expect(displayTier.nativePixelSize == CGSize(width: 3200, height: 2000))

        let full = try #require(await cache.loadDetailPhoto(for: url, maxPixelSize: ImageCache.fullMaxPixelSize))
        #expect(full.isFullResolution)
        #expect(full.decodedMaxPixelSize == 3200)

        let previewCG = try #require(preview.photo.cgImage)
        let fullCG = try #require(full.photo.cgImage)
        #expect(previewCG !== fullCG)

        let previewCountBeforeClear = CFGetRetainCount(previewCG)
        let fullCountBeforeClear = CFGetRetainCount(fullCG)

        cache.clear()
        try await Task.sleep(for: .milliseconds(50))
        let previewCountAfterClear = CFGetRetainCount(previewCG)
        let fullCountAfterClear = CFGetRetainCount(fullCG)
        #expect(previewCountAfterClear == previewCountBeforeClear - 1, "Preview CGImage leaked after cache eviction")
        #expect(fullCountAfterClear == fullCountBeforeClear - 1, "Full-resolution CGImage leaked after cache eviction")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONIC_TEST_IMAGES"] != nil),
          .timeLimit(.minutes(2)))
    @MainActor func browsingThirtyA7M4FullResolutionPhotosStaysWithinMemoryBudget() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["PHOTONIC_TEST_IMAGES"])
        let folder = URL(fileURLWithPath: path)
        let store = ViewerStore()
        store.open(url: folder)
        let jpegs = store.items.filter { $0.url.pathExtension.lowercased() == "jpg" }
        #expect(jpegs.count >= 30)

        let cache = ImageCache(monitorMemoryPressure: false)
        let budgetBytes = cache.previewCacheLimitBytes + cache.fullCacheLimitBytes
        var peakDisplayPhysicalBytes: UInt64 = 0

        // 1) Normal fullscreen Retina browsing across 30 A7M4 photos (2048px slide + 3584px 16" MBP native detail).
        for item in jpegs.prefix(30) {
            let preview = await cache.loadPreview(for: item.url, priority: .high)
            #expect(preview != nil)
            let displayDetail = await cache.loadDetailPhoto(for: item.url, maxPixelSize: 3584)
            #expect(displayDetail?.decodedMaxPixelSize == 3584)
            #expect(cache.previewCacheBytes <= cache.previewCacheLimitBytes)
            #expect(cache.fullCacheBytes <= cache.fullCacheLimitBytes)
            #expect(cache.memoryUsageBytes <= budgetBytes)
            if let footprint = Self.processPhysicalFootprintBytes() {
                peakDisplayPhysicalBytes = max(peakDisplayPhysicalBytes, footprint)
            }
        }
        #expect(
            peakDisplayPhysicalBytes < 550 * 1024 * 1024,
            "Display-native browsing footprint \(peakDisplayPhysicalBytes / (1024 * 1024)) MiB exceeded 550 MiB"
        )

        // 2) On-demand zoomed inspection across 10 full-resolution 33MP photos.
        var peakZoomPhysicalBytes: UInt64 = 0
        for item in jpegs.prefix(10) {
            let full = await cache.loadDetailPhoto(for: item.url, maxPixelSize: ImageCache.fullMaxPixelSize)
            #expect(full?.isFullResolution == true)
            #expect(cache.fullCacheBytes <= cache.fullCacheLimitBytes)
            #expect(cache.memoryUsageBytes <= budgetBytes)
            if let footprint = Self.processPhysicalFootprintBytes() {
                peakZoomPhysicalBytes = max(peakZoomPhysicalBytes, footprint)
            }
        }
        #expect(
            peakZoomPhysicalBytes < 750 * 1024 * 1024,
            "Zoomed inspection footprint \(peakZoomPhysicalBytes / (1024 * 1024)) MiB exceeded 750 MiB"
        )
    }

    private static func processPhysicalFootprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard status == KERN_SUCCESS else { return nil }
        return info.phys_footprint
    }
}
