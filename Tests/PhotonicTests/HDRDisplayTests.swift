import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Photonic

@Suite("HDR display support")
@MainActor
struct HDRDisplayTests {
    @Test func hdrSettingsEnabledByDefaultAndPersistsPreference() throws {
        let suite = "PhotonicTests.HDR.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var changes: [Bool] = []
        let settings = HDRDisplaySettings(
            defaults: defaults,
            displayHDRStatusProvider: { true },
            observeScreenChanges: false,
            onEffectiveStateChange: { changes.append($0) }
        )

        #expect(settings.isPreferredEnabled)
        #expect(settings.isDisplayReportingHDR)
        #expect(settings.isEffectivelyEnabled)
        #expect(settings.isEffectivelyEnabledSnapshot)
        #expect(settings.revision == 0)

        settings.setPreferredEnabled(false)
        #expect(!settings.isPreferredEnabled)
        #expect(!settings.isEffectivelyEnabled)
        #expect(!settings.isEffectivelyEnabledSnapshot)
        #expect(settings.revision == 1)
        #expect(changes == [false])

        // Persisted preference survives relaunch.
        let reloaded = HDRDisplaySettings(
            defaults: defaults,
            displayHDRStatusProvider: { true },
            observeScreenChanges: false
        )
        #expect(!reloaded.isPreferredEnabled)
        #expect(!reloaded.isEffectivelyEnabled)

        settings.setPreferredEnabled(true)
        #expect(settings.isPreferredEnabled)
        #expect(settings.isEffectivelyEnabled)
        #expect(settings.isEffectivelyEnabledSnapshot)
        #expect(settings.revision == 2)
        #expect(changes == [false, true])
    }

    @Test func hdrSettingsRemainsEnabledForAutoHDRDisplaysReportingSDRHeadroom() throws {
        let suite = "PhotonicTests.HDRAuto.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        @MainActor final class DisplayState {
            var reportingHDR = false
            var changes: [Bool] = []
        }
        let state = DisplayState()
        let settings = HDRDisplaySettings(
            defaults: defaults,
            displayHDRStatusProvider: { state.reportingHDR },
            observeScreenChanges: false,
            onEffectiveStateChange: { state.changes.append($0) }
        )

        // Auto HDR external displays can report 1.0 headroom until HDR engages;
        // HDR remains enabled by default so Photonic does not lock them out.
        #expect(settings.isPreferredEnabled)
        #expect(!settings.isDisplayReportingHDR)
        #expect(settings.isEffectivelyEnabled)
        #expect(settings.isEffectivelyEnabledSnapshot)

        // When macOS starts reporting EDR headroom > 1.0, status updates live.
        state.reportingHDR = true
        settings.refreshDisplayHDRStatus()
        #expect(settings.isDisplayReportingHDR)
        #expect(settings.isEffectivelyEnabled)
        #expect(settings.revision == 0)
        #expect(state.changes.isEmpty)

        // Disabling the preference turns HDR off regardless of display state.
        settings.setPreferredEnabled(false)
        #expect(!settings.isPreferredEnabled)
        #expect(!settings.isEffectivelyEnabled)
        #expect(settings.revision == 1)
        #expect(state.changes == [false])
    }

    @Test func hdrDecoderPreservesFloatHighlightsHeadroomAndFallsBackToSDRWhenDisabled() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).exr")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeExtendedHDREXR(to: url, width: 320, height: 200)

        let hdrPreview = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 160, preferHDR: true))
        #expect(hdrPreview.image.bitsPerComponent == 16)
        #expect(hdrPreview.image.bitmapInfo.contains(.floatComponents))
        #expect(PhotoLoader.isHDRImage(hdrPreview.image))
        #expect(hdrPreview.image.colorSpace.map(CGColorSpaceUsesITUR_2100TF) == true)
        #expect(hdrPreview.image.width == 160)
        #expect(hdrPreview.image.height == 100)
        if #available(macOS 26.0, *) {
            #expect(hdrPreview.image.contentHeadroom > 1.0)
        }
        #expect(maxFloatChannelValue(in: hdrPreview.image) > 1.5)

        let sdrPreview = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 160, preferHDR: false))
        #expect(sdrPreview.image.bitsPerComponent == 8)
        #expect(!sdrPreview.image.bitmapInfo.contains(.floatComponents))
        #expect(!PhotoLoader.isHDRImage(sdrPreview.image))
        #expect(sdrPreview.image.width == 160)
        #expect(sdrPreview.image.height == 100)
    }

    @Test(arguments: 1...8)
    func hdrDecoderAppliesAllEXIFOrientationsCorrectly(orientation: Int) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try writePQHDRPNG(to: url, width: 160, height: 100, orientation: orientation)

        let decoded = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 80, preferHDR: true))
        let swapped = (5...8).contains(orientation)
        #expect(decoded.image.width == (swapped ? 50 : 80))
        #expect(decoded.image.height == (swapped ? 80 : 50))
        #expect(decoded.image.bitsPerComponent == 16)
        #expect(decoded.image.bitmapInfo.contains(.floatComponents))
        #expect(PhotoLoader.isHDRImage(decoded.image))
        if #available(macOS 15.0, *) {
            #expect(decoded.image.contentHeadroom > 1.0)
        }
    }

    @Test func rgb101010PQHDRMaterializesTo16BitFloatWithHeadroom() throws {
        let pqCS = try #require(CGColorSpace(name: CGColorSpace.itur_2100_PQ))
        let width = 32
        let height = 24
        // Pack RGB101010 little-endian pixels (10 bits per channel, bright PQ ~0.85 => 870/1023).
        let channel: UInt32 = 870
        let packed: UInt32 = (channel << 20) | (channel << 10) | channel
        var pixels = [UInt32](repeating: packed, count: width * height)
        let data = Data(bytes: &pixels, count: pixels.count * MemoryLayout<UInt32>.size)
        let provider = try #require(CGDataProvider(data: data as CFData))
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
                | CGImagePixelFormatInfo.RGB101010.rawValue
        )
        let rgb10: CGImage
        if #available(macOS 15.0, *) {
            rgb10 = try #require(CGImage(
                headroom: 6.3,
                width: width,
                height: height,
                bitsPerComponent: 10,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: pqCS,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            ))
        } else {
            rgb10 = try #require(CGImage(
                width: width,
                height: height,
                bitsPerComponent: 10,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: pqCS,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            ))
        }

        let materialized = try #require(PhotoLoader.materializeMappedBitmap(rgb10, preserveHDR: true))
        #expect(materialized.width == width)
        #expect(materialized.height == height)
        #expect(materialized.bitsPerComponent == 16)
        #expect(materialized.bitmapInfo.contains(.floatComponents))
        #expect(PhotoLoader.isHDRImage(materialized))
        #expect(materialized.colorSpace.map(CGColorSpaceUsesITUR_2100TF) == true)
        if #available(macOS 15.0, *) {
            #expect(materialized.contentHeadroom > 5.0)
        }
        #expect(maxFloatChannelValue(in: materialized) > 2.0)
    }

    @Test func regularSDRImageStaysEightBitEvenWhenHDRIsEnabled() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        defer { try? FileManager.default.removeItem(at: url) }

        let cs = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: 0.8, green: 0.4, blue: 0.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        let image = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))

        let decoded = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 160, preferHDR: true))
        #expect(decoded.image.bitsPerComponent == 8)
        #expect(!decoded.image.bitmapInfo.contains(.floatComponents))
        #expect(!PhotoLoader.isHDRImage(decoded.image))
    }

    @Test func pqHDRDecodesToHDRAtFullAndSubsampledSizesAndToneMapsToSDRWhenDisabled() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try writePQHDRPNG(to: url, width: 512, height: 320, orientation: 1)

        let full = try #require(PhotoLoader.decodeDetailSync(url, maxPixelSize: 512, preferHDR: true))
        guard case .cgImage(let fullImage, _, _, _, _) = full else {
            Issue.record("Expected CGImage detail frame")
            return
        }
        #expect(PhotoLoader.isHDRImage(fullImage))
        #expect(fullImage.bitsPerComponent == 16)
        #expect(fullImage.bitmapInfo.contains(.floatComponents))
        if #available(macOS 15.0, *) {
            #expect(fullImage.contentHeadroom > 1.0)
        }

        // Subsampled preview (512 >= 128 * 4 triggers kCGImageSourceSubsampleFactor = 4).
        let subsampled = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 128, preferHDR: true))
        #expect(PhotoLoader.isHDRImage(subsampled.image))
        #expect(subsampled.image.bitsPerComponent == 16)
        #expect(subsampled.image.bitmapInfo.contains(.floatComponents))
        #expect(subsampled.image.width == 128)
        if #available(macOS 15.0, *) {
            #expect(subsampled.image.contentHeadroom > 1.0)
        }

        let sdr = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 128, preferHDR: false))
        #expect(!PhotoLoader.isHDRImage(sdr.image))
        #expect(sdr.image.bitsPerComponent == 8)
    }

    @Test func imageCacheAndWaterfallLoaderRespectHDRSettings() async throws {
        let suite = "PhotonicTests.HDRCache.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try writePQHDRPNG(to: url, width: 320, height: 200, orientation: 1)

        let settings = HDRDisplaySettings(
            defaults: defaults,
            displayHDRStatusProvider: { true },
            observeScreenChanges: false
        )
        let cache = ImageCache(monitorMemoryPressure: false, hdrSettings: settings)
        let waterfall = WaterfallImageLoader(preferHDR: { settings.isEffectivelyEnabledSnapshot })

        let hdrPreview = try #require(await cache.loadPreview(for: url, priority: .high))
        #expect(hdrPreview.photo.cgImage.map(PhotoLoader.isHDRImage) == true)

        let hdrThumb = try #require(await waterfall.thumbnail(for: ViewerItem(url: url), maxPixelSize: 160))
        #expect(PhotoLoader.isHDRImage(hdrThumb))

        // Disable HDR and clear caches -> reloads as 8-bit SDR.
        settings.setPreferredEnabled(false)
        cache.clear()
        waterfall.clearThumbnailCache()

        let sdrPreview = try #require(await cache.loadPreview(for: url, priority: .high))
        #expect(sdrPreview.photo.cgImage.map(PhotoLoader.isHDRImage) == false)

        let sdrComparison = try #require(await cache.loadDetailPhoto(for: url))
        #expect(sdrComparison.photo.cgImage.map(PhotoLoader.isHDRImage) == false)

        let sdrThumb = try #require(await waterfall.thumbnail(for: ViewerItem(url: url), maxPixelSize: 160))
        #expect(!PhotoLoader.isHDRImage(sdrThumb))
    }

    @Test func deepColor16BitSDRPreserves16BitInDetailWhileKeepingFast8BitPreview() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }

        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let width = 320
        let height = 200
        let bitmapInfo = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 16,
            bytesPerRow: 0,
            space: p3,
            bitmapInfo: bitmapInfo
        ))
        // Smooth P3 gradient with fine 16-bit transitions.
        for x in 0..<width {
            let t = CGFloat(x) / CGFloat(width - 1)
            ctx.setFillColor(CGColor(colorSpace: p3, components: [0.1 + 0.8 * t, 0.25, 0.85 - 0.6 * t, 1.0])!)
            ctx.fill(CGRect(x: x, y: 0, width: 1, height: height))
        }
        let sourceImage = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, sourceImage, nil)
        #expect(CGImageDestinationFinalize(dest))

        let preview = try #require(PhotoLoader.decodePreviewSync(url, maxPixelSize: 2048, preferHDR: true))
        #expect(preview.image.bitsPerComponent == 8)
        #expect(!PhotoLoader.isHDRImage(preview.image))
        #expect(preview.needsDeepColorUpgrade)

        // CachedPhotoPreview must not satisfy detail requests when a deep-color upgrade is available.
        let cache = ImageCache(monitorMemoryPressure: false)
        let cachedPreview = try #require(await cache.loadPreview(for: url, priority: .high))
        #expect(cachedPreview.needsDeepColorUpgrade)
        #expect(!cachedPreview.satisfies(maxPixelSize: 320))

        // Detail decode preserves 16-bit unsigned integer SDR without triggering HDR.
        let detail = try #require(await cache.loadDetailPhoto(for: url, maxPixelSize: 240))
        let detailCG = try #require(detail.photo.cgImage)
        #expect(detailCG.width == 240)
        #expect(detailCG.height == 150)
        #expect(detailCG.bitsPerComponent == 16)
        #expect(!detailCG.bitmapInfo.contains(.floatComponents))
        #expect(!PhotoLoader.isHDRImage(detailCG))
        #expect(detailCG.colorSpace?.name == CGColorSpace.displayP3)
    }

    @Test func detailDecodePreservesSharpnessWithoutSubsamplingDegradation() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        defer { try? FileManager.default.removeItem(at: url) }

        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let width = 1024
        let height = 512
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        // High-frequency 2px vertical stripe pattern to verify detail avoids coarse subsampling.
        for x in stride(from: 0, to: width, by: 2) {
            let v: CGFloat = (x / 2).isMultiple(of: 2) ? 0.95 : 0.05
            ctx.setFillColor(red: v, green: v, blue: v, alpha: 1.0)
            ctx.fill(CGRect(x: x, y: 0, width: 2, height: height))
        }
        let img = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.98] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))

        // 1024 >= 512 * 2: preview uses SubsampleFactor=2, whereas detail decodes full-res + Lanczos.
        let detailFrame = try #require(PhotoLoader.decodeDetailSync(url, maxPixelSize: 512, preferHDR: false))
        guard case .cgImage(let detailCG, _, _, _, _) = detailFrame else {
            Issue.record("Expected CGImage detail")
            return
        }
        #expect(detailCG.width == 512)
        #expect(detailCG.height == 256)

        // Verify the 2px stripes survive as alternating crisp 1px light/dark columns.
        var row = [UInt8](repeating: 0, count: 512 * 4)
        let readCtx = try #require(CGContext(
            data: &row,
            width: 512,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 512 * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        readCtx.draw(detailCG, in: CGRect(x: 0, y: 0, width: 512, height: 1))
        var minLuma = 255
        var maxLuma = 0
        for x in 100..<400 {
            let v = Int(row[x * 4])
            minLuma = min(minLuma, v)
            maxLuma = max(maxLuma, v)
        }
        #expect(maxLuma - minLuma > 150)
    }

    // MARK: - Helpers

    private func writeExtendedHDREXR(to url: URL, width: Int, height: Int) throws {
        let hdrImage = try makeExtendedHDRCGImage(width: width, height: height, peakValue: 4.0)
        let dest = try #require(CGImageDestinationCreateWithURL(
            url as CFURL, "com.ilm.openexr-image" as CFString, 1, nil
        ))
        CGImageDestinationAddImage(dest, hdrImage, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    private func writePQHDRPNG(to url: URL, width: Int, height: Int, orientation: Int) throws {
        let pqCS = try #require(CGColorSpace(name: CGColorSpace.itur_2100_PQ))
        let bitmapInfo = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 16,
            bytesPerRow: 0,
            space: pqCS,
            bitmapInfo: bitmapInfo
        ))
        // 0.85 PQ is well above SDR reference white (~0.58 PQ = 203 nits).
        let bright = try #require(CGColor(colorSpace: pqCS, components: [0.85, 0.80, 0.72, 1.0]))
        let mid = try #require(CGColor(colorSpace: pqCS, components: [0.40, 0.35, 0.30, 1.0]))
        ctx.setFillColor(mid)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(bright)
        ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
        let pqImage = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(dest, pqImage, [
            kCGImagePropertyOrientation: orientation
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
    }

    private func makeExtendedHDRCGImage(width: Int, height: Int, peakValue: Float) throws -> CGImage {
        let cs = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
                | CGImageAlphaInfo.premultipliedLast.rawValue
        )
        var pixels = [Float](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let isBrightPatch = x < width / 2 && y < height / 2
                let value: Float = isBrightPatch ? peakValue : 0.4
                pixels[idx] = value
                pixels[idx + 1] = isBrightPatch ? peakValue * 0.8 : 0.3
                pixels[idx + 2] = isBrightPatch ? peakValue * 0.5 : 0.2
                pixels[idx + 3] = 1.0
            }
        }
        let data = Data(bytes: &pixels, count: pixels.count * MemoryLayout<Float>.size)
        let provider = try #require(CGDataProvider(data: data as CFData))
        let rawImage: CGImage
        if #available(macOS 15.0, *) {
            rawImage = try #require(CGImage(
                headroom: peakValue,
                width: width,
                height: height,
                bitsPerComponent: 32,
                bitsPerPixel: 128,
                bytesPerRow: width * 16,
                space: cs,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            ))
        } else {
            rawImage = try #require(CGImage(
                width: width,
                height: height,
                bitsPerComponent: 32,
                bitsPerPixel: 128,
                bytesPerRow: width * 16,
                space: cs,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            ))
        }
        return rawImage
    }

    private func maxFloatChannelValue(in image: CGImage) -> Float {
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
        ) else { return 0 }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var peak: Float = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            peak = max(peak, pixels[i], pixels[i + 1], pixels[i + 2])
        }
        return peak
    }
}
