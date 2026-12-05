import AppKit
import CoreGraphics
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

    @Test func twoImageFolderHasUniquePageIDsAcrossWrapAround() {
        let items = makeItems(2)
        var state = SinglePhotoCarouselState()

        let initialStepped = state.synchronize(items: items, currentIndex: 0, direction: nil)
        #expect(!initialStepped)
        #expect(state.center == 0)
        #expect(state.pages.map(\.slot) == [-1, 0, 1])
        #expect(Set(state.pages.map(\.id)).count == state.pages.count)

        let firstStepped = state.synchronize(items: items, currentIndex: 1, direction: .forward)
        #expect(firstStepped)
        #expect(state.center == 1)
        #expect(Set(state.pages.map(\.id)).count == state.pages.count)
        #expect(state.pages.first { $0.slot == 0 }?.item == items[0])
        #expect(state.pages.first { $0.slot == 1 }?.item == items[1])
        #expect(state.pages.first { $0.slot == 2 }?.item == items[0])

        let wrappedStepped = state.synchronize(items: items, currentIndex: 0, direction: .forward)
        #expect(wrappedStepped)
        #expect(state.center == 2)
        #expect(Set(state.pages.map(\.id)).count == state.pages.count)
        #expect(state.pages.first { $0.slot == 2 }?.item == items[0])
        #expect(state.pages.first { $0.slot == 3 }?.item == items[1])

        state.pruneAfterSettle(items: items, currentIndex: 0)
        #expect(state.pages.map(\.slot) == [1, 2, 3])
        #expect(Set(state.pages.map(\.id)).count == 3)
    }

    @Test func rapidForwardStepsRetainVisibleOutgoingPagesUntilSettle() {
        let items = makeItems(10)
        var state = SinglePhotoCarouselState()
        state.synchronize(items: items, currentIndex: 0, direction: nil)

        for step in 1...4 {
            let stepped = state.synchronize(items: items, currentIndex: step, direction: .forward)
            #expect(stepped)
            #expect(state.center == step)
        }

        // Trailing pages within maxRetainedRadius remain mounted during rapid bursts.
        #expect(state.pages.map(\.slot) == [1, 2, 3, 4, 5])
        #expect(state.pages.count <= SinglePhotoCarouselState.maxRetainedRadius * 2 + 1)

        state.pruneAfterSettle(items: items, currentIndex: 4)
        #expect(state.pages.map(\.slot) == [3, 4, 5])
        #expect(state.pages.map(\.item) == [items[3], items[4], items[5]])
    }

    @Test func midFlightReversalKeepsOriginSlotAndJumpResetsEpoch() {
        let items = makeItems(5)
        var state = SinglePhotoCarouselState()
        state.synchronize(items: items, currentIndex: 2, direction: nil)
        let firstEpoch = state.epoch

        state.synchronize(items: items, currentIndex: 3, direction: .forward)
        #expect(state.center == 1)
        #expect(state.pages.contains { $0.slot == -1 && $0.item == items[1] })

        state.synchronize(items: items, currentIndex: 2, direction: .backward)
        #expect(state.center == 0)
        #expect(state.epoch == firstEpoch)
        #expect(state.pages.contains { $0.slot == 0 && $0.item == items[2] })

        let jumped = state.synchronize(items: items, currentIndex: 4, direction: nil)
        #expect(!jumped)
        #expect(state.epoch != firstEpoch)
        #expect(state.center == 0)
        #expect(state.pages.map(\.slot) == [-1, 0, 1])
        #expect(state.pages[1].item == items[4])
    }

    @Test func singleItemFolderNeverSteps() {
        let items = makeItems(1)
        var state = SinglePhotoCarouselState()
        let initialStepped = state.synchronize(items: items, currentIndex: 0, direction: nil)
        #expect(!initialStepped)
        #expect(state.pages.map(\.slot) == [0])
        let forwardStepped = state.synchronize(items: items, currentIndex: 0, direction: .forward)
        #expect(!forwardStepped)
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

        // Post-release momentum from the same gesture must never cascade or zoom.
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
        // Pause fingers for 120ms before lifting so release velocity decays to 0.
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

        #expect(store.pagingTransition == nil)
        store.swipeController.updateDrag(offsetPoints: -200, viewportWidth: 1000)
        #expect(store.swipeController.isDragging)
        #expect(store.swipeController.dragPages > 0)

        store.commitSwipe(.next(velocityPagesPerSecond: 2.5))
        #expect(store.currentIndex == 1)
        #expect(store.pagingTransition?.direction == .forward)
        #expect(store.pagingTransition?.releaseVelocityPagesPerSecond == 2.5)
        #expect(!store.swipeController.isDragging)

        store.swipeController.updateDrag(offsetPoints: 80, viewportWidth: 1000)
        store.commitSwipe(.cancel(velocityPagesPerSecond: -0.5))
        #expect(store.currentIndex == 1)
        #expect(store.swipeController.cancelEvent?.velocityPagesPerSecond == -0.5)

        store.setViewMode(.waterfall)
        #expect(store.pagingTransition == nil)
        #expect(store.swipeController.cancelEvent == nil)
    }

    @Test @MainActor func previewLoaderDetectsOrientationOpacityAndCachesInMemory() async throws {
        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: dir) }

        let jpegURL = dir.appendingPathComponent("portrait.jpg")
        let pngURL = dir.appendingPathComponent("alpha.png")

        // 1) Oriented opaque JPEG (640x320 stored with EXIF orientation 6 -> 320x640 display)
        let opaqueCtx = try #require(CGContext(
            data: nil, width: 640, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let opaqueCG = try #require(opaqueCtx.makeImage())
        let jpegDest = try #require(CGImageDestinationCreateWithURL(jpegURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(jpegDest, opaqueCG, [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(jpegDest))

        // 2) Transparent PNG
        let alphaCtx = try #require(CGContext(
            data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let alphaCG = try #require(alphaCtx.makeImage())
        let pngDest = try #require(CGImageDestinationCreateWithURL(pngURL as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(pngDest, alphaCG, nil)
        #expect(CGImageDestinationFinalize(pngDest))

        let jpegPreview = try #require(await ImageCache.shared.loadPreview(for: jpegURL))
        #expect(jpegPreview.nativePixelSize == CGSize(width: 320, height: 640))
        #expect(jpegPreview.isFullResolution)
        #expect(jpegPreview.isOpaque)
        #expect(ImageCache.shared.cachedPreview(for: jpegURL) != nil)
        #expect(ImageCache.shared.cachedFullImage(for: jpegURL) != nil)

        let pngPreview = try #require(await ImageCache.shared.loadPreview(for: pngURL))
        #expect(pngPreview.nativePixelSize == CGSize(width: 120, height: 80))
        #expect(pngPreview.isFullResolution)
        #expect(!pngPreview.isOpaque)
    }
}
