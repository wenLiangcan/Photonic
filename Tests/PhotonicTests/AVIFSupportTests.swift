import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Photonic

@Suite("AVIF support", .serialized)
@MainActor
struct AVIFSupportTests {
    // Compact valid AVIF fixtures (160x100 for still images, 64x64 4-frame sequence for AVIFS).
    private static let sdr8BitBase64 =
        "AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUIAAAD5bWV0YQAAAAAAAAAvaGRscgAAAAAAAAAAcGljdAAAAAAAAAAAAAAAAFBpY3R1cmVIYW5kbGVyAAAAAA5waXRtAAAAAAABAAAAHmlsb2MAAAAARAAAAQABAAAAAQAAASEAAABxAAAAKGlpbmYAAAAAAAEAAAAaaW5mZQIAAAAAAQAAYXYwMUNvbG9yAAAAAGppcHJwAAAAS2lwY28AAAAUaXNwZQAAAAAAAACgAAAAZAAAABBwaXhpAAAAAAMICAgAAAAMYXYxQ4EADAAAAAATY29scm5jbHgAAgACAAIAAAAAF2lwbWEAAAAAAAAAAQABBAECgwQAAAB5bWRhdAoLAgAABV2n8Y1fMAgyYhAAjoCCCBBAT7wCtGZxF69nlQ54eV2AJHRe1kcrWIVInzepFJqIkhDfospKf5LcLvRcaodSCmeOeIQXAXLhQ1/Ed3QTiDTqZ/+1J7PfbXRkcrKiXMPouCqoFXiMwh+C11f8"

    private static let sdr10BitBase64 =
        "AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUIAAAD5bWV0YQAAAAAAAAAvaGRscgAAAAAAAAAAcGljdAAAAAAAAAAAAAAAAFBpY3R1cmVIYW5kbGVyAAAAAA5waXRtAAAAAAABAAAAHmlsb2MAAAAARAAAAQABAAAAAQAAASEAAABeAAAAKGlpbmYAAAAAAAEAAAAaaW5mZQIAAAAAAQAAYXYwMUNvbG9yAAAAAGppcHJwAAAAS2lwY28AAAAUaXNwZQAAAAAAAACgAAAAZAAAABBwaXhpAAAAAAMKCgoAAAAMYXYxQ4EATAAAAAATY29scm5jbHgAAgACAAIAAAAAF2lwbWEAAAAAAAAAAQABBAECgwQAAABmbWRhdAoLAgAABV2n8Y1fOAgyTxAAjoCCyxRQT7wCtGZxF69nlQ54eTwCmsJep/OMLPH9eHjKCWPtf+K86UxSJMcrr7UU5sLmyCgLdeMlDj6UFHi13PXIOZF4JhZfUR6VpHg="

    private static let hdrPQ10BitBase64 =
        "AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUIAAAD5bWV0YQAAAAAAAAAvaGRscgAAAAAAAAAAcGljdAAAAAAAAAAAAAAAAFBpY3R1cmVIYW5kbGVyAAAAAA5waXRtAAAAAAABAAAAHmlsb2MAAAAARAAAAQABAAAAAQAAASEAAABPAAAAKGlpbmYAAAAAAAEAAAAaaW5mZQIAAAAAAQAAYXYwMUNvbG9yAAAAAGppcHJwAAAAS2lwY28AAAAUaXNwZQAAAAAAAACgAAAAZAAAABBwaXhpAAAAAAMKCgoAAAAMYXYxQ4EATAAAAAATY29scm5jbHgAAgACAAIAAAAAF2lwbWEAAAAAAAAAAQABBAECgwQAAABXbWRhdAoOAgAABV2n8Y1fOhIgEwgyPRAAjoCCyxRQT4ACtGYoaZ2AS7rch/3TLQQkjcTY+kgQ2027H2j0T7S82NmWziW3+tvmtURCwyFhNM3dYog="

    private static let rotatedIrot90Base64 =
        "AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUIAAAEDbWV0YQAAAAAAAAAvaGRscgAAAAAAAAAAcGljdAAAAAAAAAAAAAAAAFBpY3R1cmVIYW5kbGVyAAAAAA5waXRtAAAAAAABAAAAHmlsb2MAAAAARAAAAQABAAAAAQAAASsAAABxAAAAKGlpbmYAAAAAAAEAAAAaaW5mZQIAAAAAAQAAYXYwMUNvbG9yAAAAAHRpcHJwAAAAVGlwY28AAAAUaXNwZQAAAAAAAACgAAAAZAAAABBwaXhpAAAAAAMICAgAAAAMYXYxQ4EADAAAAAATY29scm5jbHgAAgACAAIAAAAACWlyb3QBAAAAGGlwbWEAAAAAAAAAAQABBQECgwSFAAAAeW1kYXQKCwIAAAVdp/GNXzAIMmIQAI6AgggQQE+8ArRmcRevZ5UOeHldgCR0XtZHK1iFSJ83qRSaiJIQ36LKSn+S3C70XGqHUgpnjniEFwFy4UNfxHd0E4g06mf/tSez3210ZHKyolzD6LgqqBV4jMIfgtdX/A=="

    private static let animatedAVIFSBase64 =
        "AAAALGZ0eXBhdmlzAAAAAGF2aXNhdmlmbXNmMWlzbzhtaWYxbWlhZk1BMUIAAAD5bWV0YQAAAAAAAAAvaGRscgAAAAAAAAAAcGljdAAAAAAAAAAAAAAAAFBpY3R1cmVIYW5kbGVyAAAAAA5waXRtAAAAAAABAAAAHmlsb2MAAAAARAAAAQABAAAAAQAABAAAAAAlAAAAKGlpbmYAAAAAAAEAAAAaaW5mZQIAAAAAAQAAYXYwMUNvbG9yAAAAAGppcHJwAAAAS2lwY28AAAAUaXNwZQAAAAAAAABAAAAAQAAAABBwaXhpAAAAAAMICAgAAAAMYXYxQ4EADAAAAAATY29scm5jbHgAAgACAAIAAAAAF2lwbWEAAAAAAAAAAQABBAECgwQAAALTbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAB9AAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAl90cmFrAAAAaHRraGQBAAADAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAf/////////8AAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAEAAAABAAAAAAAAkZWR0cwAAABxlbHN0AAAAAQAAAAEAAAfQAAAAAAABAAAAAAHLbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAAAgABVxAAAAAAAL2hkbHIAAAAAAAAAAHBpY3QAAAAAAAAAAAAAAABQaWN0dXJlSGFuZGxlcgAAAAF0bWluZgAAABR2bWhkAAAAAQAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAABNHN0YmwAAACcc3RzZAAAAAAAAAABAAAAjGF2MDEAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAQABAAEgAAABIAAAAAAAAAAEXTGF2YzYzLjI0LjEwMCBsaWJzdnRhdjEAAAAAAAAAAAAY//8AAAAMYXYxQ4EADAAAAAAKZmllbAEAAAAAEHBhc3AAAAABAAAAAQAAABBjY3N0AAAAAHwAAAAAAAAYc3R0cwAAAAAAAAABAAAABAAAIAAAAAAUc3RzcwAAAAAAAAABAAAAAQAAABBzZHRwAAAAACAYEBgAAAAcc3RzYwAAAAAAAAABAAAAAQAAAAQAAAABAAAAJHN0c3oAAAAAAAAAAAAAAAQAAAAlAAAAJgAAAAMAAAAbAAAAFHN0Y28AAAAAAAAAAQAABAAAAABxbWRhdAoLAgAABVV//Gr5gEAyFhAAsIIFFCCBAAAIAJXOmxXbGxYXY30yESgCAEAAAB2MAAACAAAMAJwQMhEwAgAAAEk7GAAABAAgDACbcBoBmDIZMAYABBJJOxgAAAQAIAAAH7+2gUS8SghpmA=="

    private static let hdrPQ4K10BitBase64 =
        "AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUIAAAD5bWV0YQAAAAAAAAAvaGRscgAAAAAAAAAAcGljdAAAAAAAAAAAAAAAAFBpY3R1cmVIYW5kbGVyAAAAAA5waXRtAAAAAAABAAAAHmlsb2MAAAAARAAAAQABAAAAAQAAASEAAADMAAAAKGlpbmYAAAAAAAEAAAAaaW5mZQIAAAAAAQAAYXYwMUNvbG9yAAAAAGppcHJwAAAAS2lwY28AAAAUaXNwZQAAAAAAAA+gAAALuAAAABBwaXhpAAAAAAMKCgoAAAAMYXYxQ4EQTAAAAAATY29scm5jbHgAAgACAAIAAAAAF2lwbWEAAAAAAAAAAQABBAECgwQAAADUbWRhdAoPAgAAgpd/P3bjV86EiATCMrgBEACRoBBJIggJ8ABAAIEAkrD1lhS25IjqhvsNCrRbTMaUpw4qNRvd0bboT5RFbyJMcPI4PCQUBSfPbPhY4GmDeCDQCHI1I7kc3FSapa5V3Ae/Z+8gQFyA15r9V0aqvKQ29uzUKbYNB+tBWPF9VCp5pZqXP/ZqZcd8yx0NZ2iTY2v8wiZHaVjbDdFbDbvJgh/AAIidyuRmzuwkn43WpoxCa1+7WvyioSlee0NgNcJDyFcXqC2ts3kqtA=="

    @Test func viewerStoreOpensAVIFAndAVIFSFilesAndIncludesOpenPanelTypes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PhotonicAVIF-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let avifURL = dir.appendingPathComponent("01-sample.avif")
        let uppercaseURL = dir.appendingPathComponent("02-upper.AVIF")
        let avifsURL = dir.appendingPathComponent("03-sequence.avifs")
        let ignoredURL = dir.appendingPathComponent("04-notes.txt")
        try writeFixture(Self.sdr8BitBase64, to: avifURL)
        try writeFixture(Self.sdr10BitBase64, to: uppercaseURL)
        try writeFixture(Self.animatedAVIFSBase64, to: avifsURL)
        try Data("ignore".utf8).write(to: ignoredURL)

        let store = ViewerStore(
            imageCache: ImageCache(monitorMemoryPressure: false),
            waterfallLoader: WaterfallImageLoader(),
            metadataLoader: ImageMetadataLoader(),
            releasesCachesWithoutWindow: true
        )
        store.open(url: avifURL)

        #expect(store.items.map(\.fileName) == ["01-sample.avif", "02-upper.AVIF", "03-sequence.avifs"])
        #expect(store.currentItem?.url.resolvingSymlinksInPath() == avifURL.resolvingSymlinksInPath())

        let openTypes = ViewerStore.allowedOpenPanelContentTypes(selectingComparison: false)
        let comparisonTypes = ViewerStore.allowedOpenPanelContentTypes(selectingComparison: true)
        #expect(openTypes.contains(.image))
        #expect(openTypes.contains(.folder))
        #expect(!comparisonTypes.contains(.folder))
        if let avifType = UTType(filenameExtension: "avif") {
            #expect(openTypes.contains(avifType))
            #expect(comparisonTypes.contains(avifType))
        }
        if let avifsType = UTType(filenameExtension: "avifs") {
            #expect(openTypes.contains(avifsType))
            #expect(comparisonTypes.contains(avifsType))
        }
    }

    @Test func infoPlistRegistersAVIFAndAVIFSDocumentTypes() throws {
        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let data = try Data(contentsOf: plistURL)
        let plist = try #require(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        let docTypes = try #require(plist["CFBundleDocumentTypes"] as? [[String: Any]])
        let imageDoc = try #require(docTypes.first { ($0["CFBundleTypeName"] as? String) == "Image" })
        let extensions = Set((imageDoc["CFBundleTypeExtensions"] as? [String]) ?? [])
        let contentTypes = Set((imageDoc["LSItemContentTypes"] as? [String]) ?? [])

        #expect(extensions.contains("avif"))
        #expect(extensions.contains("avifs"))
        #expect(contentTypes.contains("public.avif"))
        #expect(contentTypes.contains("public.avis"))

        let imported = try #require(plist["UTImportedTypeDeclarations"] as? [[String: Any]])
        let avisDecl = try #require(imported.first { ($0["UTTypeIdentifier"] as? String) == "public.avis" })
        let conforms = Set((avisDecl["UTTypeConformsTo"] as? [String]) ?? [])
        let tags = try #require(avisDecl["UTTypeTagSpecification"] as? [String: Any])
        let avisExts = (tags["public.filename-extension"] as? [String]) ?? []
        #expect(conforms.contains("public.image"))
        #expect(avisExts.contains("avifs"))
    }

    @Test func sdr8BitAnd10BitAVIFDecodeCleanlyAtFullAndSubsampledSizes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PhotonicAVIFSDR-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for (name, payload) in [("sdr8.avif", Self.sdr8BitBase64), ("sdr10.avif", Self.sdr10BitBase64)] {
            let url = dir.appendingPathComponent(name)
            try writeFixture(payload, to: url)

            let fullPreview = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 2048, preferHDR: true))
            #expect(fullPreview.nativeSize == CGSize(width: 160, height: 100))
            #expect(fullPreview.image.width == 160)
            #expect(fullPreview.image.height == 100)
            #expect(fullPreview.isFullResolution)
            #expect(!fullPreview.isMultiFrame)
            #expect(fullPreview.image.bitsPerComponent == 8)
            #expect(!PhotoLoader.isHDRImage(fullPreview.image))

            // 160 >= 80 * 2 triggers kCGImageSourceSubsampleFactor = 2.
            let subsampled = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 80, preferHDR: true))
            #expect(subsampled.image.width == 80)
            #expect(subsampled.image.height == 50)
            #expect(!subsampled.isFullResolution)

            let detail = try #require(PhotoLoader.decodeDetailSync(url, maxPixelSize: 2048, preferHDR: true))
            guard case .cgImage(let image, let nativeSize, let isFullResolution, _, _) = detail else {
                Issue.record("Expected CGImage detail for \(name)")
                return
            }
            #expect(nativeSize == CGSize(width: 160, height: 100))
            #expect(image.width == 160)
            #expect(image.height == 100)
            #expect(isFullResolution)
            #expect(!PhotoLoader.isHDRImage(image))
            #expect(!image.bitmapInfo.contains(.floatComponents))
            if name == "sdr10.avif" {
                #expect(fullPreview.needsDeepColorUpgrade)
                #expect(image.bitsPerComponent == 16)
            } else {
                #expect(!fullPreview.needsDeepColorUpgrade)
                #expect(image.bitsPerComponent == 8)
            }

            if av1PixelDecodeAvailable(for: url) {
                let top = sampleSRGB(image, x: 80, y: 15)
                let bottom = sampleSRGB(image, x: 80, y: 85)
                #expect(top.r > 200 && top.b < 40)
                #expect(bottom.b > 200 && bottom.r < 40)
            }
        }
    }

    @Test func hdrPQAVIFPreservesHDRWhenEnabledAndToneMapsToSDRWhenDisabled() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).avif")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeFixture(Self.hdrPQ10BitBase64, to: url)

        let hdrPreview = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 160, preferHDR: true))
        #expect(hdrPreview.image.width == 160)
        #expect(hdrPreview.image.height == 100)
        #expect(hdrPreview.image.bitsPerComponent == 16)
        #expect(hdrPreview.image.bitmapInfo.contains(.floatComponents))
        #expect(PhotoLoader.isHDRImage(hdrPreview.image))
        if #available(macOS 15.0, *) {
            #expect(hdrPreview.image.contentHeadroom > 1.0)
        }
        if av1PixelDecodeAvailable(for: url) {
            #expect(maxExtendedFloatChannel(in: hdrPreview.image) > 1.5)
        }

        let sdrPreview = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 160, preferHDR: false))
        #expect(sdrPreview.image.width == 160)
        #expect(sdrPreview.image.height == 100)
        #expect(sdrPreview.image.bitsPerComponent == 8)
        #expect(!sdrPreview.image.bitmapInfo.contains(.floatComponents))
        #expect(!PhotoLoader.isHDRImage(sdrPreview.image))
    }

    @Test func rotatedAVIFRespectsIrotOrientationInSingleAndWaterfallPipelines() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).avif")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeFixture(Self.rotatedIrot90Base64, to: url)

        let preview = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 2048, preferHDR: false))
        #expect(preview.nativeSize == CGSize(width: 100, height: 160))
        #expect(preview.image.width == 100)
        #expect(preview.image.height == 160)
        if av1PixelDecodeAvailable(for: url) {
            // 90° CCW rotation maps the red top half to the left half and blue bottom half to the right half.
            let left = sampleSRGB(preview.image, x: 15, y: 80)
            let right = sampleSRGB(preview.image, x: 85, y: 80)
            #expect(left.r > 200 && left.b < 40)
            #expect(right.b > 200 && right.r < 40)
        }

        let subsampled = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 80, preferHDR: false))
        #expect(subsampled.image.width == 50)
        #expect(subsampled.image.height == 80)

        let item = ViewerItem(url: url)
        let waterfall = WaterfallImageLoader(preferHDR: { false })
        let ratios = await waterfall.aspectRatios(for: [item])
        let ratio = try #require(ratios[item.id])
        #expect(abs(ratio - (100.0 / 160.0)) < 0.01)

        let thumb = try #require(await waterfall.thumbnail(for: item, maxPixelSize: 128))
        #expect(thumb.height > thumb.width)
    }

    @Test func animatedAVIFSLoadsPreviewDetailThumbnailAndMetadata() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).avifs")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeFixture(Self.animatedAVIFSBase64, to: url)

        let preview = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 256, preferHDR: false))
        #expect(preview.isMultiFrame)
        #expect(!preview.isFullResolution)
        #expect(preview.image.width == 64)
        #expect(preview.image.height == 64)

        let detail = try #require(PhotoLoader.decodeDetailSync(url, maxPixelSize: 256, preferHDR: false))
        guard case .multiFrameData(let data) = detail else {
            Issue.record("Expected multi-frame detail for animated AVIFS")
            return
        }
        #expect(!data.isEmpty)

        let cache = ImageCache(monitorMemoryPressure: false)
        let cachedDetail = try #require(await cache.loadDetailPhoto(for: url, maxPixelSize: 256))
        #expect(cachedDetail.photo.nsImage != nil)
        #expect(cachedDetail.nativePixelSize == CGSize(width: 64, height: 64))

        let item = ViewerItem(url: url)
        let waterfall = WaterfallImageLoader(preferHDR: { false })
        let thumb = try #require(await waterfall.thumbnail(for: item, maxPixelSize: 128))
        #expect(thumb.width == 64)
        #expect(thumb.height == 64)

        let metadata = await ImageMetadataLoader().metadata(for: url)
        #expect(metadata.rows.contains { $0.label == "Dimensions" && $0.value == "64 × 64 px" })
        #expect(metadata.rows.contains { $0.label == "File Size" })
    }

    @Test func closingLarge10BitAVIFReclaimsCachesAndPhysicalFootprint() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).avif")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeFixture(Self.hdrPQ4K10BitBase64, to: url)

        let suite = "PhotonicTests.AVIFMemory.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hdrSettings = HDRDisplaySettings(
            defaults: defaults,
            displayHDRStatusProvider: { true },
            observeScreenChanges: false
        )
        let cache = ImageCache(monitorMemoryPressure: false, hdrSettings: hdrSettings)
        let loader = WaterfallImageLoader(preferHDR: { hdrSettings.isEffectivelyEnabledSnapshot })
        let metadataLoader = ImageMetadataLoader()
        let store = ViewerStore(
            imageCache: cache,
            waterfallLoader: loader,
            metadataLoader: metadataLoader,
            releasesCachesWithoutWindow: true
        )

        // Warm up one-time CoreImage / ImageIO decoder initialization before measuring baseline.
        _ = PhotoLoader.decodePreviewSync(url, maxPixelSize: 256, preferHDR: true)
        cache.clear()
        await loader.clearMemory()
        metadataLoader.clear()
        try await Task.sleep(for: .milliseconds(2500))
        malloc_zone_pressure_relief(nil, 0)
        if let purgeable = malloc_default_purgeable_zone() {
            malloc_zone_pressure_relief(purgeable, 0)
        }
        let baselineFootprint = Self.processPhysicalFootprintBytes() ?? 0

        store.open(url: url)
        do {
            let preview = try #require(await cache.loadPreview(for: url, priority: .high))
            let detail = try #require(await cache.loadDetailPhoto(for: url, maxPixelSize: 4000))
            let thumb = try #require(await loader.thumbnail(for: ViewerItem(url: url), maxPixelSize: 512))
            _ = await metadataLoader.metadata(for: url)
            #expect(preview.photo.cgImage != nil)
            #expect(detail.photo.cgImage?.width == 4000)
            #expect(thumb.width > 0)
        }

        let loadedCacheBytes = cache.memoryUsageBytes + loader.memoryUsageBytes
        let loadedFootprint = Self.processPhysicalFootprintBytes() ?? 0
        #expect(loadedCacheBytes > 80 * 1024 * 1024)

        store.closeImage()
        #expect(store.currentItem == nil)
        #expect(cache.memoryUsageBytes == 0)
        #expect(loader.memoryUsageBytes == 0)
        #expect(metadataLoader.cachedMetadata(for: url) == nil)

        // Wait for both the 500ms reclaim pass and the post-MediaToolbox relief pass.
        try await Task.sleep(for: .milliseconds(3000))
        let closedFootprint = Self.processPhysicalFootprintBytes() ?? 0
        let loadedAboveBaseline = loadedFootprint > baselineFootprint ? loadedFootprint - baselineFootprint : 0
        let retainedAboveBaseline = closedFootprint > baselineFootprint ? closedFootprint - baselineFootprint : 0
        let releasedBytes = loadedFootprint > closedFootprint ? loadedFootprint - closedFootprint : 0

        #expect(
            loadedAboveBaseline < 40 * 1024 * 1024
                || (releasedBytes >= (loadedAboveBaseline * 3) / 4 && retainedAboveBaseline < 32 * 1024 * 1024),
            "AVIF physical footprint did not drop after closing (baseline: \(baselineFootprint / 1_048_576) MiB, loaded: \(loadedFootprint / 1_048_576) MiB, closed: \(closedFootprint / 1_048_576) MiB, retained: \(retainedAboveBaseline / 1_048_576) MiB)"
        )
    }

    private func writeFixture(_ base64: String, to url: URL) throws {
        let data = try #require(Data(base64Encoded: base64))
        try data.write(to: url)
    }

    private func av1PixelDecodeAvailable(for url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let raw = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return false
        }
        let sample = sampleSRGB(raw, x: raw.width / 2, y: raw.height / 4)
        return max(sample.r, sample.g, sample.b) > 0
    }

    private func sampleSRGB(_ image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &pixel,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return (0, 0, 0)
        }
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2])
    }

    private func maxExtendedFloatChannel(in image: CGImage) -> Float {
        guard let cs = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { return 0 }
        let width = image.width
        let height = image.height
        var pixels = [Float](repeating: 0, count: width * height * 4)
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
                | CGImageAlphaInfo.premultipliedLast.rawValue
        )
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 32,
            bytesPerRow: width * 16,
            space: cs,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return 0
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var peak: Float = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            peak = max(peak, pixels[index], pixels[index + 1], pixels[index + 2])
        }
        return peak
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
