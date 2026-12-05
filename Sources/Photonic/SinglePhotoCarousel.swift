import AppKit
import SwiftUI

struct SinglePhotoCarousel: View {
    private struct NavigationKey: Equatable {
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var state = SinglePhotoCarouselState()
    @State private var stripPosition: CGFloat = 0
    @State private var interactiveDragPages: CGFloat = 0
    @State private var isSliding = false
    @State private var slideGeneration = 0

    private var navigationKey: NavigationKey {
        NavigationKey(
            itemID: item.id,
            transitionID: transition?.id,
            itemCount: viewer.items.count
        )
    }

    var body: some View {
        ZStack {
            if reduceMotion {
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
            } else {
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
                    .modifier(CarouselPageTransform(
                        slot: CGFloat(page.slot),
                        stripPosition: stripPosition,
                        dragPages: interactiveDragPages,
                        pageSpacing: SinglePhotoCarouselState.pageSpacing
                    ))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(reduceMotion ? .easeOut(duration: 0.16) : nil, value: item.id)
        .onChange(of: navigationKey, initial: true) { _, _ in
            handleNavigationChange()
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
        let direction = transition?.direction
        let stepped = state.synchronize(
            items: viewer.items,
            currentIndex: viewer.currentIndex,
            direction: direction
        )

        let prefetchURLs = SinglePhotoCarouselState.prefetchURLs(
            items: viewer.items,
            currentIndex: viewer.currentIndex,
            direction: direction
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

        if !stepped {
            slideGeneration &+= 1
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                stripPosition = CGFloat(state.center)
                interactiveDragPages = 0
                isSliding = false
            }
            return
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
            state.pruneAfterSettle(items: viewer.items, currentIndex: viewer.currentIndex)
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

/// GPU-composited horizontal translation in normalized page coordinates.
/// Because viewport width (`size.width`) is read live inside `effectValue(size:)`
/// and never placed in `animatableData`, window resizing never drifts or animates.
private struct CarouselPageTransform: GeometryEffect {
    let slot: CGFloat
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
        let dx = (slot - (stripPosition + dragPages)) * stride
        return ProjectionTransform(CGAffineTransform(translationX: dx, y: 0))
    }
}

private struct CarouselPhoto: View {
    let item: ViewerItem
    let selected: Bool
    let isSliding: Bool
    let rotation: Double
    let zoomCommand: ZoomCommand?
    let onSingleClick: () -> Void

    @State private var preview: CachedPhotoPreview?
    @State private var original: NSImage?
    @State private var failed = false
    @State private var showLoadingIndicator = false
    @State private var lastRotation = 0.0
    @State private var offscreenResetCommand: ZoomCommand?

    private var resolvedPreview: CachedPhotoPreview? {
        preview ?? ImageCache.shared.cachedPreview(for: item.url)
    }

    private var displayedImage: NSImage? {
        if let original { return original }
        if let resolvedPreview { return resolvedPreview.image }
        return ImageCache.shared.cachedFullImage(for: item.url)
    }

    private var showingFullResolution: Bool {
        original != nil || (resolvedPreview == nil && ImageCache.shared.cachedFullImage(for: item.url) != nil)
    }

    private var nativePixelSize: CGSize? {
        showingFullResolution ? nil : resolvedPreview?.nativePixelSize
    }

    private var isOpaque: Bool {
        if let resolvedPreview { return resolvedPreview.isOpaque }
        if let full = original ?? ImageCache.shared.cachedFullImage(for: item.url) {
            return full.isPhotonicOpaque
        }
        return false
    }

    var body: some View {
        ZStack {
            if let image = displayedImage {
                ImageCanvas(
                    item: item,
                    image: image,
                    nativePixelSize: nativePixelSize,
                    isOpaque: isOpaque,
                    rotationDegrees: selected ? rotation : lastRotation,
                    zoomCommand: selected ? zoomCommand : offscreenResetCommand,
                    onSingleClick: onSingleClick
                )
            } else if failed {
                ContentUnavailableView("Unable to display image", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            } else if showLoadingIndicator {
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
            }
        }
        .task(id: item.url) {
            if let cached = ImageCache.shared.cachedPreview(for: item.url) {
                preview = cached
                return
            }
            if let cachedFull = ImageCache.shared.cachedFullImage(for: item.url) {
                original = cachedFull
                return
            }

            let indicatorTask = Task {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                if displayedImage == nil && !failed {
                    showLoadingIndicator = true
                }
            }
            defer { indicatorTask.cancel() }

            let loaded = await ImageCache.shared.loadPreview(for: item.url)
            guard !Task.isCancelled else { return }
            if let loaded {
                preview = loaded
                showLoadingIndicator = false
            } else if selected {
                let fallback = await ImageCache.shared.loadImage(for: item.url)
                guard !Task.isCancelled else { return }
                original = fallback
                failed = fallback == nil
                showLoadingIndicator = false
            }
        }
        .task(id: selected) {
            if selected {
                if original != nil || resolvedPreview?.isFullResolution == true {
                    return
                }
                if isSliding {
                    // Defer full-resolution GPU texture upload until after the
                    // slide finishes so 120Hz frame pacing stays rock solid.
                    try? await Task.sleep(for: .milliseconds(340))
                    guard !Task.isCancelled else { return }
                }
                if let cachedFull = ImageCache.shared.cachedFullImage(for: item.url) {
                    original = cachedFull
                    return
                }
                let image = await ImageCache.shared.loadImage(for: item.url)
                guard !Task.isCancelled else { return }
                original = image
                failed = image == nil && resolvedPreview == nil
                showLoadingIndicator = false
            } else {
                // Keep the outgoing photo's visual state while it slides offscreen,
                // then release full-res memory and reset zoom/rotation cleanly so
                // peeking back at it later shows a fresh 100% centered frame.
                try? await Task.sleep(for: .milliseconds(380))
                guard !Task.isCancelled else { return }
                if resolvedPreview != nil {
                    original = nil
                }
                lastRotation = 0
                offscreenResetCommand = ZoomCommand(action: .reset)
            }
        }
    }
}

private extension NSImage {
    var isPhotonicOpaque: Bool {
        guard let cgImage = cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return false
        }
        return PhotoLoader.isOpaque(cgImage)
    }
}
