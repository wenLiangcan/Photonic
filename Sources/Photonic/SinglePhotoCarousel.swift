import AppKit
import SwiftUI

struct SinglePhotoCarousel: View {
    private struct NavigationKey: Equatable {
        let epoch: Int
        let step: Int
        let itemID: String
        let transitionID: UUID?
        let itemCount: Int
    }

    let item: ViewerItem
    let transition: PagingTransition?
    let rotationDegrees: Double
    let zoomCommand: ZoomCommand?
    @ObservedObject var swipeController: SinglePhotoSwipeController
    let onSingleClick: () -> Void

    @EnvironmentObject private var viewer: ViewerStore
    @ObservedObject private var hdrSettings = HDRDisplaySettings.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var state = SinglePhotoCarouselState()
    @State private var stripPosition: CGFloat = 0
    @State private var interactiveDragPages: CGFloat = 0
    @State private var isSliding = false
    @State private var slideGeneration = 0

    private var navigationKey: NavigationKey {
        NavigationKey(
            epoch: viewer.pagingEpoch,
            step: viewer.pagingStep,
            itemID: item.id,
            transitionID: transition?.id,
            itemCount: viewer.items.count
        )
    }

    var body: some View {
        Group {
            if reduceMotion {
                ZStack {
                    CarouselPhoto(
                        item: item,
                        selected: true,
                        isSliding: false,
                        rotation: rotationDegrees,
                        zoomCommand: zoomCommand,
                        onSingleClick: onSingleClick
                    )
                    .id(item.id)
                    .transition(.opacity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .animation(.easeOut(duration: 0.16), value: item.id)
            } else {
                ZStack {
                    ForEach(state.pages) { page in
                        let selected = page.slot == state.center
                        CarouselPhoto(
                            item: page.item,
                            selected: selected,
                            isSliding: isSliding || swipeController.isDragging,
                            rotation: rotationDegrees,
                            zoomCommand: zoomCommand,
                            onSingleClick: onSingleClick
                        )
                        .allowsHitTesting(selected)
                        .accessibilityHidden(!selected)
                        .modifier(CarouselSlotPosition(
                            slot: CGFloat(page.slot),
                            pageSpacing: SinglePhotoCarouselState.pageSpacing
                        ))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Animate the container strip rather than individual pages so
                // newly inserted slots during rapid multi-step bursts always
                // ride smoothly from offscreen and never pop in over center.
                .modifier(CarouselStripTransform(
                    stripPosition: stripPosition,
                    dragPages: interactiveDragPages,
                    pageSpacing: SinglePhotoCarouselState.pageSpacing
                ))
                .clipped()
            }
        }
        .onChange(of: navigationKey, initial: true) { _, _ in
            handleNavigationChange()
        }
        .onChange(of: hdrSettings.revision) { _, _ in
            let prefetchURLs = SinglePhotoCarouselState.prefetchURLs(
                items: viewer.items,
                currentIndex: viewer.currentIndex,
                direction: transition?.direction
            )
            ImageCache.shared.prefetchPreviews(for: prefetchURLs)
        }
        .onChange(of: swipeController.dragPages) { _, newDragPages in
            guard !reduceMotion, swipeController.isDragging else { return }
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                interactiveDragPages = newDragPages
            }
        }
        .onChange(of: swipeController.cancelEvent) { _, event in
            guard let event else { return }
            handleSwipeCancel(event)
        }
        .onDisappear {
            ImageCache.shared.cancelPrefetches()
        }
    }

    private func handleNavigationChange() {
        let syncResult = state.synchronize(
            items: viewer.items,
            epoch: viewer.pagingEpoch,
            step: viewer.pagingStep,
            anchorIndex: viewer.pagingAnchorIndex
        )

        let prefetchURLs = SinglePhotoCarouselState.prefetchURLs(
            items: viewer.items,
            currentIndex: viewer.currentIndex,
            direction: transition?.direction
        )
        ImageCache.shared.prefetchPreviews(for: prefetchURLs)

        guard !reduceMotion else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                stripPosition = CGFloat(state.center)
                interactiveDragPages = 0
                isSliding = false
            }
            return
        }

        switch syncResult {
        case .reset:
            slideGeneration &+= 1
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                stripPosition = CGFloat(state.center)
                interactiveDragPages = 0
                isSliding = false
            }
            return
        case .unchanged:
            if interactiveDragPages != 0 {
                withAnimation(.spring(duration: 0.26, bounce: 0.0)) {
                    interactiveDragPages = 0
                }
            }
            return
        case .stepped:
            break
        }

        slideGeneration &+= 1
        let generation = slideGeneration
        isSliding = true

        let target = Double(state.center)
        let currentVisual = Double(stripPosition) + Double(interactiveDragPages)
        let remaining = target - currentVisual

        let animation: Animation
        if let releaseVelocity = transition?.releaseVelocityPagesPerSecond {
            let v0 = SinglePhotoCarouselState.normalizedSpringVelocity(
                pageVelocity: releaseVelocity,
                remainingPages: remaining
            )
            animation = .interpolatingSpring(duration: 0.30, bounce: 0.0, initialVelocity: v0)
        } else {
            animation = .spring(duration: 0.32, bounce: 0.0)
        }

        withAnimation(animation, completionCriteria: .logicallyComplete) {
            stripPosition = CGFloat(state.center)
            interactiveDragPages = 0
        } completion: {
            guard slideGeneration == generation else { return }
            isSliding = false
            state.pruneAfterSettle(items: viewer.items)
        }
    }

    private func handleSwipeCancel(_ event: SinglePhotoSwipeController.CancelEvent) {
        guard !reduceMotion else {
            interactiveDragPages = 0
            return
        }
        let remaining = -Double(interactiveDragPages)
        let v0 = SinglePhotoCarouselState.normalizedSpringVelocity(
            pageVelocity: event.velocityPagesPerSecond,
            remainingPages: remaining
        )
        withAnimation(.interpolatingSpring(duration: 0.26, bounce: 0.0, initialVelocity: v0)) {
            interactiveDragPages = 0
        }
    }
}

/// Static per-page slot offset in live viewport units (non-animatable so window
/// resizing tracks immediately with zero drift).
private struct CarouselSlotPosition: GeometryEffect {
    let slot: CGFloat
    let pageSpacing: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        let stride = size.width + pageSpacing
        return ProjectionTransform(CGAffineTransform(translationX: slot * stride, y: 0))
    }
}

/// GPU-composited horizontal translation of the entire strip in normalized page
/// coordinates. Viewport width (`size.width`) is read live inside `effectValue`
/// and never placed in `animatableData`, so resizing never drifts or animates.
private struct CarouselStripTransform: GeometryEffect {
    var stripPosition: CGFloat
    var dragPages: CGFloat
    let pageSpacing: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(stripPosition, dragPages) }
        set {
            stripPosition = newValue.first
            dragPages = newValue.second
        }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let stride = size.width + pageSpacing
        let dx = -(stripPosition + dragPages) * stride
        return ProjectionTransform(CGAffineTransform(translationX: dx, y: 0))
    }
}

private struct CarouselPhoto: View {
    private struct PreviewTaskKey: Equatable {
        let url: URL
        let hdrRevision: UInt64
    }

    private struct DetailTaskKey: Equatable {
        let selected: Bool
        let requiredPixelSize: Int?
        let hdrRevision: UInt64
    }

    let item: ViewerItem
    let selected: Bool
    let isSliding: Bool
    let rotation: Double
    let zoomCommand: ZoomCommand?
    let onSingleClick: () -> Void

    @ObservedObject private var hdrSettings = HDRDisplaySettings.shared
    @State private var preview: CachedPhotoPreview?
    @State private var previewHDRRevision: UInt64?
    @State private var detail: CachedDetailPhoto?
    @State private var detailHDRRevision: UInt64?
    @State private var requiredPixelSize: Int?
    @State private var failed = false
    @State private var showLoadingIndicator = false
    @State private var lastRotation = 0.0
    @State private var offscreenResetCommand: ZoomCommand?

    private var currentPreview: CachedPhotoPreview? {
        if let preview, previewHDRRevision == hdrSettings.revision {
            return preview
        }
        return ImageCache.shared.cachedPreview(for: item.url)
    }

    private var currentDetail: CachedDetailPhoto? {
        if let detail, detailHDRRevision == hdrSettings.revision {
            return detail
        }
        return ImageCache.shared.cachedDetailPhoto(
            for: item.url,
            minPixelSize: requiredPixelSize ?? ImageCache.previewMaxPixelSize
        )
    }

    private var displayedPhoto: DecodedPhoto? {
        if let detail, detailHDRRevision == hdrSettings.revision { return detail.photo }
        if let currentPreview { return currentPreview.photo }
        if let cachedDetail = ImageCache.shared.cachedDetailPhoto(for: item.url) { return cachedDetail.photo }
        // Retain the previous mode's bitmap while the new HDR/SDR decode finishes to avoid flashing.
        if let detail { return detail.photo }
        return preview?.photo
    }

    private var nativePixelSize: CGSize? {
        if let detail { return detail.nativePixelSize }
        if let currentPreview { return currentPreview.nativePixelSize }
        if let preview { return preview.nativePixelSize }
        return ImageCache.shared.cachedDetailPhoto(for: item.url)?.nativePixelSize
    }

    private var isOpaque: Bool {
        if let detail { return detail.isOpaque }
        if let currentPreview { return currentPreview.isOpaque }
        if let preview { return preview.isOpaque }
        if let cached = ImageCache.shared.cachedDetailPhoto(for: item.url) {
            return cached.isOpaque
        }
        return false
    }

    var body: some View {
        ZStack {
            if let photo = displayedPhoto {
                ImageCanvas(
                    item: item,
                    photo: photo,
                    nativePixelSize: nativePixelSize,
                    isOpaque: isOpaque,
                    allowedDynamicRange: hdrSettings.isEffectivelyEnabled ? .high : .standard,
                    rotationDegrees: selected ? rotation : lastRotation,
                    zoomCommand: selected ? zoomCommand : offscreenResetCommand,
                    onSingleClick: onSingleClick,
                    onRequiredPixelSizeChange: { nextPixels in
                        if nextPixels != requiredPixelSize {
                            requiredPixelSize = nextPixels
                        }
                    }
                )
            } else if failed {
                ContentUnavailableView("Unable to display image", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            } else if selected && showLoadingIndicator {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: rotation, initial: true) {
            if selected { lastRotation = rotation }
        }
        .onChange(of: selected) {
            if selected {
                lastRotation = rotation
                offscreenResetCommand = nil
            } else {
                showLoadingIndicator = false
            }
        }
        .task(id: PreviewTaskKey(url: item.url, hdrRevision: hdrSettings.revision)) {
            let revision = hdrSettings.revision
            if let cached = ImageCache.shared.cachedPreview(for: item.url) {
                preview = cached
                previewHDRRevision = revision
                failed = false
                showLoadingIndicator = false
                return
            }
            if let cachedDetail = ImageCache.shared.cachedDetailPhoto(for: item.url),
               selected || cachedDetail.decodedMaxPixelSize <= ImageCache.previewMaxPixelSize {
                detail = cachedDetail
                detailHDRRevision = revision
                failed = false
                showLoadingIndicator = false
                return
            }

            let loaded = await ImageCache.shared.loadPreview(
                for: item.url,
                priority: selected ? .high : .normal
            )
            guard !Task.isCancelled else { return }
            if let loaded {
                preview = loaded
                previewHDRRevision = revision
                failed = false
                showLoadingIndicator = false
            }
        }
        .task(id: DetailTaskKey(
            selected: selected,
            requiredPixelSize: selected ? requiredPixelSize : nil,
            hdrRevision: hdrSettings.revision
        )) {
            let revision = hdrSettings.revision
            if selected {
                ImageCache.shared.prioritizePreview(for: item.url)
                if displayedPhoto == nil {
                    failed = false
                }

                let indicatorTask = Task {
                    try? await Task.sleep(for: .milliseconds(120))
                    guard !Task.isCancelled else { return }
                    if displayedPhoto == nil && !failed {
                        showLoadingIndicator = true
                    }
                }
                defer {
                    indicatorTask.cancel()
                    showLoadingIndicator = false
                }

                if currentPreview == nil && currentDetail == nil {
                    let initialMinPixels = requiredPixelSize ?? ImageCache.previewMaxPixelSize
                    if let cachedDetail = ImageCache.shared.cachedDetailPhoto(for: item.url, minPixelSize: initialMinPixels) {
                        detail = cachedDetail
                        detailHDRRevision = revision
                        failed = false
                        if requiredPixelSize == nil || !cachedDetail.isOversized(for: initialMinPixels) {
                            return
                        }
                    } else if let loadedPreview = await ImageCache.shared.loadPreview(for: item.url, priority: .high) {
                        guard !Task.isCancelled else { return }
                        preview = loadedPreview
                        previewHDRRevision = revision
                        failed = false
                        indicatorTask.cancel()
                        showLoadingIndicator = false
                    }
                }

                guard !Task.isCancelled else { return }

                // Wait for ImageCanvas to measure the exact physical screen pixels
                // before decoding a display-resolution detail bitmap. If no preview
                // could be decoded (e.g. multi-frame or fallback formats), proceed
                // immediately so the detail fallback path can load the image.
                let targetPixels: Int
                if let measured = requiredPixelSize {
                    targetPixels = measured
                } else if currentPreview != nil {
                    return
                } else {
                    targetPixels = ImageCache.previewMaxPixelSize
                }

                // Upgrade on demand whenever the current display size, bit depth,
                // or zoom needs sharper pixels than the slide preview, or for
                // animated multi-frame images (GIF/AVIFS) and preview fallbacks.
                if let activeDetail = currentDetail, activeDetail.satisfies(maxPixelSize: targetPixels) {
                    detail = activeDetail
                    detailHDRRevision = revision
                    failed = false
                    guard activeDetail.isOversized(for: targetPixels) else { return }
                    // Zoomed back out: the zoom-tier bitmap is several times larger
                    // than the window needs. Keep showing it briefly so quick
                    // zoom toggles stay instant, then swap in a display-sized
                    // decode that replaces it in the cache so it can be freed.
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    let compact = await ImageCache.shared.loadDetailPhoto(
                        for: item.url,
                        maxPixelSize: targetPixels,
                        preferCompact: true
                    )
                    guard !Task.isCancelled, let compact else { return }
                    detail = compact
                    detailHDRRevision = revision
                    return
                }
                if let activePreview = currentPreview, activePreview.satisfies(maxPixelSize: targetPixels) {
                    if detailHDRRevision != revision {
                        detail = nil
                        detailHDRRevision = nil
                    }
                    failed = false
                    return
                }

                let isZoomDemand = targetPixels >= ImageCache.zoomDetailPixelSize
                if currentPreview != nil && isSliding && !isZoomDemand {
                    // Wait for the 120Hz slide animation to settle before uploading
                    // the display-resolution bitmap.
                    try? await Task.sleep(for: .milliseconds(340))
                    guard !Task.isCancelled else { return }
                }

                if let cachedDetail = ImageCache.shared.cachedDetailPhoto(for: item.url, minPixelSize: targetPixels),
                   !cachedDetail.isOversized(for: targetPixels) {
                    detail = cachedDetail
                    detailHDRRevision = revision
                    failed = false
                    return
                }

                let loaded = await ImageCache.shared.loadDetailPhoto(
                    for: item.url,
                    maxPixelSize: targetPixels,
                    preferCompact: !isZoomDemand
                )
                guard !Task.isCancelled else { return }
                if let loaded {
                    detail = loaded
                    detailHDRRevision = revision
                    failed = false
                } else if currentPreview == nil {
                    failed = true
                }
            } else {
                showLoadingIndicator = false
                // Keep the outgoing photo's visual state while it slides offscreen,
                // then release heavy detail bitmaps and reset zoom/rotation cleanly.
                try? await Task.sleep(for: .milliseconds(380))
                guard !Task.isCancelled else { return }
                lastRotation = 0
                offscreenResetCommand = ZoomCommand(action: .reset)
                // Neighbors only need a slide preview. If none is available (for
                // example after the preview cache was trimmed), fetch one so a
                // large still-image detail bitmap is not kept alive offscreen.
                // Animated AppKit images keep their detail to preserve playback.
                if currentPreview == nil,
                   let heldDetail = detail,
                   heldDetail.photo.cgImage != nil,
                   heldDetail.decodedMaxPixelSize > ImageCache.previewMaxPixelSize {
                    if let loadedPreview = await ImageCache.shared.loadPreview(for: item.url, priority: .low) {
                        guard !Task.isCancelled else { return }
                        preview = loadedPreview
                        previewHDRRevision = revision
                    }
                    guard !Task.isCancelled else { return }
                }
                if currentPreview != nil {
                    detail = nil
                    detailHDRRevision = nil
                }
            }
        }
    }
}
