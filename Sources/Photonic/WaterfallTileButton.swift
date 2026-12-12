import AppKit
import QuartzCore

/// Pure Core Animation tile slot with zero `NSView`/`NSButton`/`NSTextField`
/// overhead per tile during scrolling. `face` is kept free of sublayers and
/// mipmap generation so WindowServer composites rounded tiles directly without
/// offscreen mask passes or texture upload spikes.
@MainActor
final class WaterfallTile {
    let layer = CALayer()
    private let face = CALayer()
    private let placeholder = CALayer()
    private let border = CALayer()

    static let cornerRadius: CGFloat = 9

    fileprivate static let disabledActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "contents": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "transform": NSNull(),
        "sublayerTransform": NSNull(),
        "borderColor": NSNull(),
        "borderWidth": NSNull(),
        "backgroundColor": NSNull(),
        "shadowOpacity": NSNull(),
        "shadowRadius": NSNull(),
        "shadowOffset": NSNull(),
        "shadowPath": NSNull(),
        "zPosition": NSNull(),
        "onOrderIn": NSNull(),
        "onOrderOut": NSNull(),
        "sublayers": NSNull()
    ]

    private static var cachedSymbol: CGImage?
    private static var didLoadSymbol = false
    private static var symbol: CGImage? {
        // Avoid initializing AppKit's NSApplication in headless unit tests.
        guard NSApp != nil else { return nil }
        if !didLoadSymbol {
            didLoadSymbol = true
            let config = NSImage.SymbolConfiguration(pointSize: 20, weight: .ultraLight)
                .applying(.init(paletteColors: [.white]))
            cachedSymbol = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?
                .withSymbolConfiguration(config)?
                .cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        return cachedSymbol
    }

    private static let shadowCGColor = CGColor(gray: 0, alpha: 1)
    private static let placeholderFillCGColor = CGColor(gray: 0, alpha: 0.18)
    private static let normalBorderCGColor = CGColor(gray: 1, alpha: 0.08)
    private static let hoverBorderCGColor = CGColor(gray: 1, alpha: 0.2)

    private(set) var item: ViewerItem?
    private var pixelSize = 0
    private var loadingEnabled = false
    private var inViewport = false
    private var scrolling = false
    private(set) var isSelected = false
    private(set) var isHovered = false
    private var hdrEnabled = false
    private var hdrRevision: UInt64 = 0
    private var displayedImage: CGImage?
    private var previewTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var needsDetail = false
    private var hasPreview = false
    private var drawnSize: CGSize = .zero
    private var contentsScale: CGFloat = 0

    init(contentsScale: CGFloat) {
        layer.actions = Self.disabledActions
        layer.masksToBounds = false
        layer.shadowColor = Self.shadowCGColor
        layer.shadowOffset = CGSize(width: 0, height: -5)
        layer.shadowOpacity = 0.28
        layer.shadowRadius = 8

        face.actions = Self.disabledActions
        face.cornerRadius = Self.cornerRadius
        face.cornerCurve = .continuous
        face.masksToBounds = true
        face.backgroundColor = Self.placeholderFillCGColor
        face.contentsGravity = .resizeAspectFill
        face.minificationFilter = .linear
        face.magnificationFilter = .linear
        layer.addSublayer(face)

        placeholder.actions = Self.disabledActions
        placeholder.contents = Self.symbol
        placeholder.contentsGravity = .resizeAspect
        placeholder.opacity = 0.22
        layer.addSublayer(placeholder)

        border.actions = Self.disabledActions
        border.cornerRadius = Self.cornerRadius
        border.cornerCurve = .continuous
        border.masksToBounds = false
        border.borderWidth = 1
        border.borderColor = Self.normalBorderCGColor
        layer.addSublayer(border)

        setContentsScale(contentsScale)
    }

    func setContentsScale(_ scale: CGFloat) {
        let clamped = max(scale, 1.0)
        guard clamped != contentsScale else { return }
        contentsScale = clamped
        layer.contentsScale = clamped
        face.contentsScale = clamped
        placeholder.contentsScale = clamped
        border.contentsScale = clamped
    }

    func setFrame(_ frame: CGRect) {
        if layer.frame != frame {
            layer.frame = frame
        }
        guard frame.size != drawnSize else { return }
        drawnSize = frame.size
        let bounds = CGRect(origin: .zero, size: frame.size)
        face.frame = bounds
        border.frame = bounds
        placeholder.frame = CGRect(x: bounds.midX - 12, y: bounds.midY - 12, width: 24, height: 24)
        layer.shadowPath = CGPath(
            roundedRect: bounds,
            cornerWidth: Self.cornerRadius,
            cornerHeight: Self.cornerRadius,
            transform: nil
        )
    }

    func setSelected(_ selected: Bool, accentColor: CGColor) {
        guard isSelected != selected else { return }
        isSelected = selected
        applyBorder(accentColor: accentColor)
    }

    func refreshAccentColor(_ accentColor: CGColor) {
        if isSelected {
            border.borderColor = accentColor
        }
    }

    func setHovered(_ hovered: Bool, accentColor: CGColor) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        applyAppearance(accentColor: accentColor)
    }

    private func applyBorder(accentColor: CGColor) {
        let hover = isHovered && !scrolling
        border.borderWidth = isSelected ? 2 : 1
        border.borderColor = isSelected
            ? accentColor
            : (hover ? Self.hoverBorderCGColor : Self.normalBorderCGColor)
    }

    private func applyAppearance(accentColor: CGColor) {
        let hover = isHovered && !scrolling
        applyBorder(accentColor: accentColor)
        layer.shadowOpacity = hover ? 0.42 : 0.28
        layer.shadowRadius = hover ? 14 : 8
        layer.zPosition = hover ? 1 : 0
        layer.sublayerTransform = hover
            ? CATransform3DMakeScale(1.008, 1.008, 1)
            : CATransform3DIdentity
    }

    func configure(
        item: ViewerItem,
        frame: CGRect,
        selected: Bool,
        accentColor: CGColor,
        size: Int,
        enabled: Bool,
        inViewport: Bool,
        scrolling: Bool,
        hdrEnabled: Bool,
        hdrRevision: UInt64
    ) {
        setFrame(frame)
        let changed = self.item != item
        let hdrChanged = self.hdrRevision != hdrRevision
        let hdrFlagChanged = self.hdrEnabled != hdrEnabled
        let reload = changed || pixelSize != size || loadingEnabled != enabled || hdrChanged
        let wasHoverActive = self.isHovered && !self.scrolling
        let nextHoverActive = self.isHovered && !scrolling
        let restyle = self.isSelected != selected || wasHoverActive != nextHoverActive || changed

        self.isSelected = selected
        self.scrolling = scrolling
        self.inViewport = inViewport
        self.hdrEnabled = hdrEnabled
        self.hdrRevision = hdrRevision

        if changed {
            self.item = item
        } else if hdrFlagChanged {
            updateLayerDynamicRange(for: displayedImage)
        }
        if layer.isHidden {
            layer.isHidden = false
        }
        if restyle {
            applyAppearance(accentColor: accentColor)
        }

        if reload {
            cancelLoads()
            pixelSize = size
            loadingEnabled = enabled
            if enabled {
                startLoading(item, size: size, changed: changed)
            } else if changed {
                show(nil)
            }
        } else if inViewport, previewTask != nil {
            WaterfallImageLoader.shared.prioritizeThumbnail(for: item, maxPixelSize: size)
        }
        updateDetail()
    }

    /// Lightweight scroll-step update for tiles that were already configured in
    /// the previous viewport sample: avoids redundant layer property writes.
    func updateViewportState(
        inViewport: Bool,
        scrolling: Bool,
        selected: Bool,
        accentColor: CGColor
    ) {
        let wasHoverActive = isHovered && !self.scrolling
        let becameInViewport = !self.inViewport && inViewport
        self.inViewport = inViewport
        self.scrolling = scrolling

        if isSelected != selected || wasHoverActive != (isHovered && !scrolling) {
            isSelected = selected
            applyAppearance(accentColor: accentColor)
        }
        if becameInViewport, previewTask != nil, let item {
            WaterfallImageLoader.shared.prioritizeThumbnail(for: item, maxPixelSize: pixelSize)
        }
        if needsDetail {
            updateDetail()
        }
    }

    private func startLoading(_ item: ViewerItem, size: Int, changed: Bool) {
        let loader = WaterfallImageLoader.shared

        // Synchronous in-memory cache fast-path: display immediately inside the
        // current CATransaction with zero async Task allocation or blank flash.
        if item.isNetworkFile {
            if let cached = loader.cachedNetworkPreview(for: item, maxPixelSize: size) {
                show(cached.image)
                hasPreview = true
                needsDetail = !cached.isFinal
                updateDetail()
                return
            }
        } else if let cached = loader.cachedThumbnail(for: item, maxPixelSize: size) {
            show(cached)
            return
        }

        if changed {
            show(nil)
        }

        let priority = inViewport
        previewTask = Task { @MainActor [weak self] in
            if item.isNetworkFile {
                let preview = await loader.networkPreview(for: item, maxPixelSize: size)
                guard !Task.isCancelled, let self, self.item == item else { return }
                self.previewTask = nil
                if let preview { self.show(preview.image) }
                self.hasPreview = preview != nil
                self.needsDetail = preview?.isFinal != true
                self.updateDetail()
            } else {
                let image = await loader.thumbnail(for: item, maxPixelSize: size, highPriority: priority)
                guard !Task.isCancelled, let self, self.item == item else { return }
                self.previewTask = nil
                if let image { self.show(image) }
            }
        }
    }

    private func updateDetail() {
        guard needsDetail, inViewport, !(hasPreview && scrolling), let item else {
            detailTask?.cancel()
            detailTask = nil
            return
        }
        guard detailTask == nil else { return }
        let size = pixelSize
        detailTask = Task { @MainActor [weak self] in
            let image = await WaterfallImageLoader.shared.thumbnail(
                for: item,
                maxPixelSize: size,
                highPriority: true
            )
            guard !Task.isCancelled, let self, self.item == item else { return }
            self.needsDetail = false
            self.detailTask = nil
            if let image { self.show(image) }
        }
    }

    private func show(_ image: CGImage?) {
        guard displayedImage !== image else { return }
        displayedImage = image
        updateLayerDynamicRange(for: image)
        face.contents = image
        if let image, PhotoLoader.isOpaque(image) {
            face.backgroundColor = nil
            face.isOpaque = true
        } else {
            face.isOpaque = false
            face.backgroundColor = Self.placeholderFillCGColor
        }
        placeholder.isHidden = image != nil
    }

    private func updateLayerDynamicRange(for image: CGImage?) {
        let allowHDR = hdrEnabled && image.map(PhotoLoader.isHDRImage) == true
        if #available(macOS 26.0, *) {
            face.preferredDynamicRange = allowHDR ? .constrainedHigh : .standard
        } else {
            if #available(macOS 15.0, *) {
                face.toneMapMode = allowHDR ? .ifSupported : .automatic
            }
            face.wantsExtendedDynamicRangeContent = allowHDR
        }
    }

    private func cancelLoads() {
        previewTask?.cancel()
        previewTask = nil
        detailTask?.cancel()
        detailTask = nil
        needsDetail = false
        hasPreview = false
    }

    func recycle() {
        cancelLoads()
        isHovered = false
        isSelected = false
        layer.isHidden = true
        layer.zPosition = 0
        layer.sublayerTransform = CATransform3DIdentity
        item = nil
        show(nil)
    }
}

/// Shared hover gradient + filename caption attached only to the single hovered
/// tile while stationary, keeping all scrolling tiles free of text/gradient layers.
@MainActor
final class WaterfallHoverOverlay {
    private let container = CALayer()
    private let gradient = CAGradientLayer()
    private let caption = CATextLayer()
    private static let captionFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)

    init() {
        container.actions = WaterfallTile.disabledActions
        container.cornerRadius = WaterfallTile.cornerRadius
        container.cornerCurve = .continuous
        container.masksToBounds = true

        gradient.actions = WaterfallTile.disabledActions
        gradient.colors = [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 0.7)]
        container.addSublayer(gradient)

        caption.actions = WaterfallTile.disabledActions
        caption.font = Self.captionFont
        caption.fontSize = 10.5
        caption.foregroundColor = CGColor(gray: 1, alpha: 0.9)
        caption.truncationMode = .end
        caption.isWrapped = false
        container.addSublayer(caption)
    }

    func attach(to tile: WaterfallTile, text: String, contentsScale: CGFloat) {
        let bounds = tile.layer.bounds
        let scale = max(contentsScale, 1.0)
        container.contentsScale = scale
        gradient.contentsScale = scale
        caption.contentsScale = scale

        if container.superlayer !== tile.layer {
            container.removeFromSuperlayer()
            // Insert below the tile's border sublayer so the border stays crisp on top.
            let insertIndex = UInt32(max(0, (tile.layer.sublayers?.count ?? 1) - 1))
            tile.layer.insertSublayer(container, at: insertIndex)
        }

        container.frame = bounds
        gradient.frame = bounds
        let flipped = container.contentsAreFlipped()
        gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        gradient.endPoint = CGPoint(x: 0.5, y: flipped ? 1 : 0)
        let captionY = flipped ? max(0, bounds.height - 24) : 9
        caption.frame = CGRect(x: 10, y: captionY, width: max(0, bounds.width - 20), height: 15)
        caption.string = text
    }

    func detach() {
        if container.superlayer != nil {
            container.removeFromSuperlayer()
        }
    }
}
