import AppKit
import CoreGraphics
import QuartzCore
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Testing
@testable import Photonic

@Suite("Waterfall end-to-start layout")
@MainActor
struct WaterfallRegressionTests {
    @Test func scrollingFromTheLastImageDoesNotChangeExtentOrInstantiateAllImages() throws {
        let items = (1...1200).map { ViewerItem(url: URL(fileURLWithPath: "/virtual/image-\($0).jpg")) }
        let ratios = Dictionary(uniqueKeysWithValues: items.enumerated().map { index, item in
            (item.id, CGFloat([1.0, 0.66, 1.5, 1.78, 0.56, 3.0][index % 6]))
        })
        let layout = WaterfallLayoutResult(items: items, availableWidth: 1500, preferredWidth: 220,
                                          aspectRatios: ratios, spacing: 12)
        let last = try #require(layout.tiles.first { $0.item == items.last })
        let initialHeight = layout.contentSize.height
        #expect(last.frame.maxY <= initialHeight)
        var visited = Set<String>()
        for offset in stride(from: max(0, initialHeight - 900), through: 0, by: -300) {
            let visible = layout.visibleTiles(canvasMinY: -offset, viewportHeight: 900)
            let expected = layout.columns.flatMap { $0 }.filter { $0.frame.maxY >= offset - 450 && $0.frame.minY <= offset + 1350 }
            #expect(visible.map(\.id) == expected.map(\.id))
            #expect(visible.count < 100)
            visited.formUnion(visible.map(\.id))
            #expect(layout.contentSize.height == initialHeight)
        }
        let top = layout.visibleTiles(canvasMinY: 64, viewportHeight: 900)
        visited.formUnion(top.map(\.id))
        #expect(top.contains { $0.item == items.first })
        #expect(visited.count == items.count)
    }

    @Test(arguments: [200.0, 800.0, 1440.0])
    func scrollingKeepsVisibleTilesLoadedBetweenViewportUpdates(height: CGFloat) {
        let items = (0..<500).map { ViewerItem(url: URL(fileURLWithPath: "/virtual/\($0).jpg")) }
        let layout = WaterfallLayoutResult(items: items, availableWidth: 1280, preferredWidth: 220,
                                           aspectRatios: [:], spacing: 12)
        var viewport = WaterfallViewport(canvasMinY: 0, isScrolling: false)
        var loaded = Set<String>()
        var updates = 0
        let forward = Array(stride(from: 0, through: 2400, by: 12))
        let offsets = forward + forward.reversed() + [12_000, 50, -32, 0]
        for offset in offsets {
            let y = CGFloat(offset)
            let next = viewport.moving(to: -y, viewportHeight: height)
            if next != viewport {
                updates += 1
                viewport = next
                loaded = Set(layout.visibleTiles(canvasMinY: next.canvasMinY, viewportHeight: height).map(\.id))
            }
            let onScreen = layout.tiles.filter { $0.frame.maxY >= y && $0.frame.minY <= y + height }
            #expect(onScreen.allSatisfy { loaded.contains($0.id) && viewport.mayIntersect($0.frame, height: height) })
        }
        #expect(updates <= offsets.count / 4 + 5)
    }

    @Test(arguments: [120.0, 220.0, 420.0])
    func allAnchorsExistBeforeTheirImagesLoad(width: Double) {
        let items = (1...120).map { ViewerItem(url: URL(fileURLWithPath: "/virtual/\($0).jpg")) }
        let layout = WaterfallLayoutResult(items: items, availableWidth: 1000, preferredWidth: width,
                                          aspectRatios: [:], spacing: 12)
        #expect(layout.tiles.map(\.id) == items.map(\.id))
        for column in layout.columns {
            for (previous, next) in zip(column, column.dropFirst()) {
                #expect(next.frame.minY >= previous.frame.maxY + 11.99)
            }
        }
    }

    @Test func concurrentRequestsShareThumbnailsAndCacheHitsHaveNoFrameDelay() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        let pixel = try #require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGOoBwAAgQCA05RTSgAAAABJRU5ErkJggg=="
        ))
        try pixel.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let loader = WaterfallImageLoader()
        let item = ViewerItem(url: url)
        async let first = loader.thumbnail(for: item, maxPixelSize: 120)
        async let second = loader.thumbnail(for: item, maxPixelSize: 128)
        let (a, b) = await (first, second)
        let image = try #require(a)
        #expect(image === b)

        let start = ContinuousClock.now
        for _ in 0..<96 {
            let cached = await loader.thumbnail(for: item, maxPixelSize: 128)
            #expect(cached === image)
        }
        // A 16 ms delivery gate would take at least 1.5 s for these hits.
        #expect(start.duration(to: .now) < .seconds(1))
    }

    @Test func networkJPEGUsesOrientedPreviewAndInvalidatesSavedThumbnailsAfterEdits() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let url = directory.appendingPathComponent("photo.jpg")

        func writeJPEG(width: Int, embedPreview: Bool) throws {
            let canvas = try #require(CGContext(data: nil, width: width, height: 480, bitsPerComponent: 8,
                                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let image = try #require(canvas.makeImage())
            let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, [
                kCGImagePropertyOrientation: 6, kCGImageDestinationEmbedThumbnail: embedPreview
            ] as CFDictionary)
            #expect(CGImageDestinationFinalize(destination))
        }

        try writeJPEG(width: 960, embedPreview: true)
        let storage = try #require(URLSessionConfiguration.ephemeral.urlCache)
        let disk = NetworkThumbnailDiskCache(storage: storage)
        let loader = WaterfallImageLoader(diskCache: disk)
        let original = ViewerItem(url: url, networkVolume: "test-share")
        let early = await loader.networkPreview(for: original, maxPixelSize: 1024)
        let preview = try #require(early)
        let repeated = await loader.networkPreview(for: original, maxPixelSize: 1024)
        #expect(repeated?.image === preview.image)
        #expect(!preview.isFinal)
        #expect(preview.image.height > preview.image.width)
        let ratios = await loader.aspectRatios(for: [original])
        #expect(ratios[original.id] == 0.5)
        let sharp = await loader.thumbnail(for: original, maxPixelSize: 512)
        #expect(sharp?.width == 256 && sharp?.height == 512)

        // A fresh loader must use the local cache even when the source is unavailable.
        try files.moveItem(at: url, to: directory.appendingPathComponent("original.jpg"))
        let reopened = WaterfallImageLoader(diskCache: disk)
        let saved = await reopened.networkPreview(for: original, maxPixelSize: 512)
        #expect(saved?.isFinal == true && saved?.image.height == 512)
        let savedRatios = await reopened.aspectRatios(for: [original])
        #expect(savedRatios[original.id] == 0.5)

        try writeJPEG(width: 1440, embedPreview: false)
        let edited = ViewerItem(url: directory.appendingPathComponent("photo.jpg"), networkVolume: "test-share")
        #expect(edited.thumbnailVersion != original.thumbnailVersion)
        let missing = await reopened.networkPreview(for: edited, maxPixelSize: 512)
        #expect(missing == nil)
        let fallback = await reopened.thumbnail(for: edited, maxPixelSize: 512)
        #expect(fallback?.height == 512 && fallback?.width == 171)
    }

    @Test func cacheControlsClearEntriesAndRememberTheLimit() async throws {
        let suite = "PhotonicTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = try #require(URLSessionConfiguration.ephemeral.urlCache)
        let cache = NetworkThumbnailDiskCache(storage: storage)
        #expect(cache.limitMiB == 256)

        cache.insert([1.5], for: "album")
        #expect(cache.ratios(for: "album", count: 1) == [1.5])
        cache.clear()
        #expect(cache.ratios(for: "album", count: 1) == nil)
        #expect(cache.limitMiB == 256)

        cache.setLimitMiB(32, defaults: defaults)
        #expect(storage.diskCapacity == 32 * 1024 * 1024)
        // Only the saved preference is needed for this launch check.
        let unavailable = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(NetworkThumbnailDiskCache(directory: unavailable, defaults: defaults).limitMiB == 32)
        cache.insert([2], for: "album")
        cache.setLimitMiB(0, defaults: defaults)
        cache.insert([3], for: "disabled")
        #expect(cache.ratios(for: "album", count: 1) == nil)
        #expect(NetworkThumbnailDiskCache(directory: unavailable, defaults: defaults).limitMiB == 0)

        cache.setLimitMiB(64, defaults: defaults)
        #expect(cache.ratios(for: "disabled", count: 1) == nil)
        cache.insert([4], for: "enabled")
        #expect(cache.ratios(for: "enabled", count: 1) == [4])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONIC_TEST_IMAGES"] != nil),
          .timeLimit(.minutes(1)))
    func suppliedImageSetLoadsFromEndToStartAndCanceledRequestsDoNotDelayNewImages() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["PHOTONIC_TEST_IMAGES"])
        let urls = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path),
                                                               includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "jpg" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        #expect(urls.count >= 120)
        let loader = WaterfallImageLoader()
        let items = urls.map { ViewerItem(url: $0) }
        let ratios = await loader.aspectRatios(for: items)
        #expect(ratios.count == items.count)
        for item in items.reversed() {
            let image = await loader.thumbnail(for: item, maxPixelSize: 128)
            #expect(image != nil, "Unable to decode \(item.fileName)")
        }
        let first = try #require(items.first)
        let requests = (0..<200).map { _ in Task { await loader.thumbnail(for: first, maxPixelSize: 128) } }
        try await Task.sleep(for: .milliseconds(100))
        requests.forEach { $0.cancel() }
        for request in requests { _ = await request.value }
        let clock = ContinuousClock()
        let start = clock.now
        let fresh = await loader.thumbnail(for: first, maxPixelSize: 128)
        #expect(fresh != nil)
        #expect(start.duration(to: clock.now) < .seconds(1), "Canceled requests left a delivery backlog")
    }

    @Test func layoutFastHitTestingAndLookupResolveTilesAndGapsAccurately() throws {
        let items = (0..<600).map { ViewerItem(url: URL(fileURLWithPath: "/virtual/hit-\($0).jpg")) }
        let ratios = Dictionary(uniqueKeysWithValues: items.enumerated().map { index, item in
            (item.id, CGFloat([0.66, 1.33, 1.5, 0.8, 1.78][index % 5]))
        })
        let layout = WaterfallLayoutResult(
            items: items,
            availableWidth: 1200,
            preferredWidth: 210,
            aspectRatios: ratios,
            spacing: 12
        )

        for sampleIndex in stride(from: 0, to: items.count, by: 17) {
            let tile = layout.tiles[sampleIndex]
            #expect(layout.tile(forID: tile.id)?.id == tile.id)
            let centerHit = layout.tile(at: CGPoint(x: tile.frame.midX, y: tile.frame.midY))
            #expect(centerHit?.id == tile.id)
            // 6pt below maxY lies inside the 12pt vertical spacing gap before the next row.
            let verticalGap = layout.tile(at: CGPoint(x: tile.frame.midX, y: tile.frame.maxY + 6))
            #expect(verticalGap == nil)
        }
        #expect(layout.tile(at: CGPoint(x: -10, y: 20)) == nil)

        if let firstColumnSecond = layout.columns.first.flatMap({ $0.count > 1 ? $0[1].item : nil }) {
            #expect(layout.destination(from: layout.columns[0][0].item, moving: .down) == firstColumnSecond)
            #expect(layout.destination(from: firstColumnSecond, moving: .up) == layout.columns[0][0].item)
        }
    }

    @Test func synchronousThumbnailAndAspectRatioFastPathsAvoidBlankFlashesAndSurviveViewToggles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let urls = try (0..<4).map { index -> URL in
            let url = directory.appendingPathComponent("img-\(index).jpg")
            let width = index.isMultiple(of: 2) ? 300 : 180
            let height = 200
            let ctx = try #require(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            let image = try #require(ctx.makeImage())
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            #expect(CGImageDestinationFinalize(dest))
            return url
        }

        let loader = WaterfallImageLoader(preferHDR: { false })
        let items = urls.map { ViewerItem(url: $0) }
        #expect(!loader.cachedAspectRatios(for: items).isComplete)
        #expect(loader.cachedThumbnail(for: items[0], maxPixelSize: 256) == nil)

        let decoded = try #require(await loader.thumbnail(for: items[0], maxPixelSize: 256, highPriority: true))
        #expect(loader.cachedThumbnail(for: items[0], maxPixelSize: 256) === decoded)

        let resolvedRatios = await loader.aspectRatios(for: items)
        #expect(resolvedRatios.count == items.count)
        let cachedBeforeRelease = loader.cachedAspectRatios(for: items)
        #expect(cachedBeforeRelease.isComplete)
        #expect(abs((cachedBeforeRelease.ratios[items[0].id] ?? 0) - 1.5) < 0.01)
        #expect(abs((cachedBeforeRelease.ratios[items[1].id] ?? 0) - 0.9) < 0.01)

        // Switching to Single view releases thumbnail bitmaps while preserving aspect ratios.
        await loader.releaseThumbnails()
        #expect(loader.memoryUsageBytes == 0)
        #expect(loader.cachedThumbnail(for: items[0], maxPixelSize: 256) == nil)
        #expect(loader.cachedAspectRatios(for: items).isComplete)

        // Closing the viewer clears aspect ratios as well.
        await loader.clearMemory()
        #expect(!loader.cachedAspectRatios(for: items).isComplete)
        #expect(await loader.aspectRatioCacheCount == 0)
    }

    @Test func pureLayerTileGridVirtualizesLayersReusesPoolAndSustains60HzFrameBudget() throws {
        let items = (0..<1200).map { ViewerItem(url: URL(fileURLWithPath: "/virtual/perf-\($0).jpg")) }
        let ratios = Dictionary(uniqueKeysWithValues: items.enumerated().map { index, item in
            (item.id, CGFloat([1.5, 0.67, 1.33, 1.0, 0.75, 1.78][index % 6]))
        })
        let layout = WaterfallLayoutResult(
            items: items,
            availableWidth: 1400,
            preferredWidth: 220,
            aspectRatios: ratios,
            spacing: 12
        )
        let store = ViewerStore(
            imageCache: ImageCache(monitorMemoryPressure: false),
            waterfallLoader: WaterfallImageLoader(preferHDR: { false })
        )
        let activity = WaterfallScrollActivity()
        let rootLayer = CALayer()
        rootLayer.isGeometryFlipped = true
        let grid = WaterfallTileGrid(containerLayer: rootLayer)
        defer { grid.tearDown() }

        let canvas = WaterfallCanvas(
            layout: layout,
            viewer: store,
            selectionIndex: 0,
            pixelSize: 512,
            displayScale: 2.0,
            loadingEnabled: false,
            activity: activity,
            hdrEnabled: false,
            hdrRevision: 0
        )
        let key = WaterfallTileGrid.ConfigKey(
            layoutID: layout.id,
            pixelSize: 512,
            displayScale: 2.0,
            loadingEnabled: false,
            hdrEnabled: false,
            hdrRevision: 0
        )
        let viewportHeight: CGFloat = 900
        #expect(grid.refresh(
            canvas: canvas,
            clipMinY: 0,
            viewportHeight: viewportHeight,
            scrolling: false,
            force: true,
            configChanged: true,
            nextKey: key
        ))
        #expect(grid.activeTileCount > 0 && grid.activeTileCount < 120)

        // Hover attaches only while stationary and clears immediately when scrolling begins.
        let firstTile = try #require(layout.tiles.first)
        let hoverResult = grid.updateHover(
            atLayoutPoint: CGPoint(x: firstTile.frame.midX, y: firstTile.frame.midY),
            in: layout,
            scrolling: false
        )
        #expect(hoverResult.changed)
        #expect(hoverResult.toolTip == firstTile.item.fileName)
        #expect(grid.hoveredTileID == firstTile.id)

        let clearedOnScroll = grid.updateHover(
            atLayoutPoint: CGPoint(x: firstTile.frame.midX, y: firstTile.frame.midY),
            in: layout,
            scrolling: true
        )
        #expect(clearedOnScroll.changed)
        #expect(grid.hoveredTileID == nil)

        // Simulate 240 continuous 60Hz scroll steps across the full 1200-item height.
        let maxScrollY = max(0, layout.contentSize.height - viewportHeight)
        let step = max(12, maxScrollY / 240)
        let start = ContinuousClock.now
        var y: CGFloat = 0
        for _ in 0..<240 {
            y = min(maxScrollY, y + step)
            _ = grid.refresh(
                canvas: canvas,
                clipMinY: y,
                viewportHeight: viewportHeight,
                scrolling: true,
                force: false,
                configChanged: false,
                nextKey: key
            )
        }
        let elapsed = start.duration(to: .now)
        // 240 frames at 60Hz is a 4.0s budget; incremental pure-layer diffing + pooling
        // across all 240 steps must finish in < 200ms total (< 0.8ms/frame average).
        #expect(elapsed < .milliseconds(200), "240 scroll frames took \(elapsed)")
        #expect((rootLayer.sublayers?.count ?? 0) <= grid.activeTileCount + 24)
        #expect(NSApp == nil)
    }
}
