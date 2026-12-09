import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Photonic

@Suite("Independent viewer windows", .serialized)
@MainActor
struct ViewerWindowTests {
    @Test func openingNavigatingAndClosingOneViewerPreservesTheOther() {
        // Nonexistent fixture paths avoid filesystem writes and desktop effects.
        let directory = URL(fileURLWithPath: "/photonic-nonexistent-test-fixtures")
        let first = ViewerStore()
        let second = ViewerStore()
        first.open(urls: [directory.appendingPathComponent("a.jpg"), directory.appendingPathComponent("b.jpg")])
        first.rotateClockwise()
        let original = first.currentItem
        second.open(urls: [directory.appendingPathComponent("c.jpg"), directory.appendingPathComponent("d.jpg")])
        second.next()
        second.setViewMode(.waterfall)
        #expect(first.currentItem == original)
        #expect(first.rotationQuarterTurns == 1)
        #expect(first.viewMode == .single)
        second.closeImage()
        #expect(first.currentItem == original)
        #expect(first.items.count == 2)
        #expect(second.currentItem == nil)
        first.closeImage()
    }

    @Test func closingLastViewerReleasesAllImageCachesWhileActiveSiblingPreservesThem() async throws {
        let files = FileManager.default
        let urlA = files.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        let urlB = files.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        defer {
            try? files.removeItem(at: urlA)
            try? files.removeItem(at: urlB)
        }
        try writeTestJPEG(to: urlA, width: 1600, height: 1200)
        try writeTestJPEG(to: urlB, width: 1600, height: 1200)

        let cache = ImageCache(monitorMemoryPressure: false)
        let loader = WaterfallImageLoader()
        let first = ViewerStore(imageCache: cache, waterfallLoader: loader, releasesCachesWithoutWindow: true)
        let second = ViewerStore(imageCache: cache, waterfallLoader: loader, releasesCachesWithoutWindow: true)
        first.open(urls: [urlA])
        second.open(urls: [urlB])

        let previewA = await cache.loadPreview(for: urlA, priority: .high)
        let detailA = await cache.loadDetailPhoto(for: urlA, maxPixelSize: 2048)
        let thumbA = await loader.thumbnail(for: ViewerItem(url: urlA), maxPixelSize: 512)
        _ = await ImageMetadataLoader.shared.metadata(for: urlA)
        #expect(previewA != nil)
        #expect(detailA != nil)
        #expect(thumbA != nil)
        #expect(cache.cachedPreview(for: urlA) != nil)
        #expect(cache.cachedDetailPhoto(for: urlA) != nil)
        #expect(loader.memoryUsageBytes > 0)
        #expect(ImageMetadataLoader.shared.cachedMetadata(for: urlA) != nil)

        // Closing the second viewer while the first is still open preserves caches.
        second.closeImage()
        #expect(cache.cachedPreview(for: urlA) != nil)
        #expect(loader.memoryUsageBytes > 0)

        // Closing the last open viewer releases preview, detail, waterfall, and metadata caches.
        first.closeImage()
        #expect(cache.cachedPreview(for: urlA) == nil)
        #expect(cache.cachedDetailPhoto(for: urlA) == nil)
        #expect(loader.memoryUsageBytes == 0)
        #expect(ImageMetadataLoader.shared.cachedMetadata(for: urlA) == nil)
    }

    @Test func imageCacheClearCancelsInFlightLoadsWithoutReinserting() async throws {
        let files = FileManager.default
        let url = files.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        defer { try? files.removeItem(at: url) }
        try writeTestJPEG(to: url, width: 2400, height: 1800)

        let cache = ImageCache(monitorMemoryPressure: false)
        let previewTask = Task { await cache.loadPreview(for: url, priority: .high) }
        let detailTask = Task { await cache.loadDetailPhoto(for: url, maxPixelSize: 2400) }
        await Task.yield()

        cache.clear()
        let (preview, detail) = await (previewTask.value, detailTask.value)
        try await Task.sleep(for: .milliseconds(100))

        #expect(preview == nil)
        #expect(detail == nil)
        #expect(cache.memoryUsageBytes == 0)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONIC_TEST_IMAGES"] != nil),
          .timeLimit(.minutes(2)))
    func closingTestImageFolderReleasesCachesAndReclaimsMemory() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["PHOTONIC_TEST_IMAGES"])
        let folder = URL(fileURLWithPath: path)
        let cache = ImageCache(monitorMemoryPressure: false)
        let loader = WaterfallImageLoader()
        let store = ViewerStore(imageCache: cache, waterfallLoader: loader, releasesCachesWithoutWindow: true)

        cache.clear()
        await loader.clearMemory()
        ImageMetadataLoader.shared.clear()
        malloc_zone_pressure_relief(nil, 0)
        let baselineFootprint = Self.processPhysicalFootprintBytes() ?? 0

        store.open(url: folder)
        let sample = Array(store.items.prefix(20))
        #expect(sample.count >= 10)

        for item in sample {
            _ = await cache.loadPreview(for: item.url, priority: .high)
            _ = await cache.loadDetailPhoto(for: item.url, maxPixelSize: 3584)
            _ = await loader.thumbnail(for: item, maxPixelSize: 512)
            _ = await ImageMetadataLoader.shared.metadata(for: item.url)
        }

        let loadedCacheBytes = cache.memoryUsageBytes + loader.memoryUsageBytes
        let loadedFootprint = Self.processPhysicalFootprintBytes() ?? 0
        #expect(loadedCacheBytes > 50 * 1024 * 1024)

        store.closeImage()
        #expect(store.currentItem == nil)
        #expect(cache.memoryUsageBytes == 0)
        #expect(loader.memoryUsageBytes == 0)

        // Wait for the post-close reclaim pass to finish.
        try await Task.sleep(for: .milliseconds(600))
        #expect(cache.memoryUsageBytes == 0)
        #expect(loader.memoryUsageBytes == 0)

        let closedFootprint = Self.processPhysicalFootprintBytes() ?? 0
        let retainedAboveBaseline = closedFootprint > baselineFootprint ? closedFootprint - baselineFootprint : 0
        let loadedAboveBaseline = loadedFootprint > baselineFootprint ? loadedFootprint - baselineFootprint : 0
        let releasedBytes = loadedFootprint > closedFootprint ? loadedFootprint - closedFootprint : 0
        #expect(
            loadedAboveBaseline < 40 * 1024 * 1024 || releasedBytes >= loadedAboveBaseline / 2,
            "Physical footprint did not drop after closing photos (baseline: \(baselineFootprint / 1_048_576) MiB, loaded: \(loadedFootprint / 1_048_576) MiB, closed: \(closedFootprint / 1_048_576) MiB, retained: \(retainedAboveBaseline / 1_048_576) MiB)"
        )
    }

    @Test(arguments: 1...8)
    func vImageDecoderMatchesImageIOOrientationAndColors(orientation: Int) throws {
        let files = FileManager.default
        let url = files.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        defer { try? files.removeItem(at: url) }

        // Draw an asymmetric 4-quadrant 160x100 image (R top-left, G top-right, B bottom-left, Y bottom-right).
        let width = 160
        let height = 100
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        // CoreGraphics origin is bottom-left.
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1) // bottom-left: Blue
        ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
        ctx.setFillColor(red: 1, green: 1, blue: 0, alpha: 1) // bottom-right: Yellow
        ctx.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height / 2))
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1) // top-left: Red
        ctx.fill(CGRect(x: 0, y: height / 2, width: width / 2, height: height / 2))
        ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1) // top-right: Green
        ctx.fill(CGRect(x: width / 2, y: height / 2, width: width / 2, height: height / 2))
        let baseImage = try #require(ctx.makeImage())

        let dest = try #require(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(dest, baseImage, [
            kCGImagePropertyOrientation: orientation,
            kCGImageDestinationLossyCompressionQuality: 1.0
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))

        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary))
        let reference = try #require(CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 80,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary))
        let actual = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 80)?.image)

        #expect(actual.width == reference.width)
        #expect(actual.height == reference.height)

        func sampleRGBA(_ image: CGImage, x: Int, y: Int) -> (Int, Int, Int) {
            var pixel = [UInt8](repeating: 0, count: 4)
            let sampleCtx = CGContext(
                data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            sampleCtx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
            return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
        }

        // Compare all 4 quadrant centers (1/4 and 3/4 along each axis) against ImageIO reference.
        let points = [
            (actual.width / 4, actual.height / 4),
            (actual.width * 3 / 4, actual.height / 4),
            (actual.width / 4, actual.height * 3 / 4),
            (actual.width * 3 / 4, actual.height * 3 / 4)
        ]
        for (px, py) in points {
            let ref = sampleRGBA(reference, x: px, y: py)
            let got = sampleRGBA(actual, x: px, y: py)
            #expect(abs(ref.0 - got.0) <= 12 && abs(ref.1 - got.1) <= 12 && abs(ref.2 - got.2) <= 12,
                    "Orientation \(orientation) mismatch at (\(px),\(py)): expected \(ref), got \(got)")
        }
    }

    private func writeTestJPEG(to url: URL, width: Int, height: Int) throws {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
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
