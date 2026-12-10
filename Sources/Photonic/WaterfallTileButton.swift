import AppKit
import QuartzCore

/// A native button retains its click tracking, tooltip and accessibility action
/// while Core Animation moves the already-decoded bitmap with the document.
@MainActor
final class WaterfallTileButton: NSButton {
    private let face = CALayer()
    private let placeholder = CALayer()
    private let gradient = CAGradientLayer()
    private let caption = NSTextField(labelWithString: "")
    private static let symbol: CGImage? = {
        let config = NSImage.SymbolConfiguration(pointSize: 20, weight: .ultraLight)
            .applying(.init(paletteColors: [.white]))
        return NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }()

    private weak var viewer: ViewerStore?
    private var item: ViewerItem?
    private var pixelSize = 0
    private var loadingEnabled = false
    private var inViewport = false
    private var scrolling = false
    private var selected = false
    private var hovering = false
    private var hdrEnabled = false
    private var hdrRevision: UInt64 = 0
    private var displayedImage: CGImage?
    private var previewTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var needsDetail = false
    private var hasPreview = false
    private var tracking: NSTrackingArea?
    private var drawnSize: CGSize?

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { updateAppearance() }

    init() {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        target = self
        action = #selector(openPhoto)
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        face.cornerRadius = 9
        face.cornerCurve = .continuous
        face.masksToBounds = true
        face.backgroundColor = NSColor.black.withAlphaComponent(0.18).cgColor
        face.contentsGravity = .resizeAspectFill
        face.minificationFilter = .trilinear
        face.magnificationFilter = .linear
        face.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
                        "borderColor": NSNull(), "borderWidth": NSNull(), "transform": NSNull()]
        layer?.addSublayer(face)
        placeholder.contents = Self.symbol
        placeholder.contentsGravity = .resizeAspect
        placeholder.opacity = 0.22
        face.addSublayer(placeholder)
        gradient.colors = [NSColor.clear.cgColor, NSColor.black.withAlphaComponent(0.7).cgColor]
        gradient.isHidden = true
        face.addSublayer(gradient)
        caption.textColor = .white.withAlphaComponent(0.9)
        caption.font = .systemFont(ofSize: 10.5, weight: .medium)
        caption.lineBreakMode = .byTruncatingTail
        caption.isHidden = true
        caption.setAccessibilityElement(false)
        addSubview(caption)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        guard bounds.size != drawnSize else { return }
        drawnSize = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        face.frame = bounds
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 9, cornerHeight: 9, transform: nil)
        placeholder.frame = CGRect(x: bounds.midX - 12, y: bounds.midY - 12, width: 24, height: 24)
        gradient.frame = bounds
        // Sublayers follow their parent layer's geometry on macOS.
        let bottom: CGFloat = face.contentsAreFlipped() ? 1 : 0
        gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        gradient.endPoint = CGPoint(x: 0.5, y: bottom)
        caption.frame = CGRect(x: 10, y: max(0, bounds.height - 25), width: max(0, bounds.width - 20), height: 16)
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if tracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
            addTrackingArea(area)
            tracking = area
        }
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; updateAppearance() }
    override func mouseExited(with event: NSEvent) { hovering = false; updateAppearance() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        synchronizeContentsScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        synchronizeContentsScale()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func synchronizeContentsScale() {
        let scale = max(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0, 1.0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        face.contentsScale = scale
        placeholder.contentsScale = scale
        gradient.contentsScale = scale
        CATransaction.commit()
    }

    private func updateAppearance() {
        let hover = hovering && !scrolling
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        face.borderWidth = selected ? 2 : 1
        face.borderColor = selected ? NSColor.controlAccentColor.cgColor : NSColor.white.withAlphaComponent(hover ? 0.2 : 0.08).cgColor
        layer?.shadowOpacity = hover ? 0.42 : 0.28
        layer?.shadowRadius = hover ? 14 : 8
        layer?.shadowOffset = CGSize(width: 0, height: -5)
        layer?.zPosition = hover ? 1 : 0
        let scale: CGFloat = hover ? 1.008 : 1
        layer?.sublayerTransform = CATransform3DMakeScale(scale, scale, 1)
        gradient.isHidden = !hover
        caption.isHidden = !hover
        CATransaction.commit()
    }

    @objc private func openPhoto() {
        if let item { viewer?.showInSingleView(item) }
    }

    func configure(item: ViewerItem, viewer: ViewerStore, selected: Bool, size: Int,
                   enabled: Bool, inViewport: Bool, scrolling: Bool,
                   hdrEnabled: Bool = false, hdrRevision: UInt64 = 0) {
        self.viewer = viewer
        let changed = self.item != item
        let hdrChanged = self.hdrRevision != hdrRevision
        let hdrFlagChanged = self.hdrEnabled != hdrEnabled
        let reload = changed || pixelSize != size || loadingEnabled != enabled || hdrChanged
        let restyle = self.selected != selected || self.scrolling != scrolling || changed
        self.selected = selected
        self.scrolling = scrolling
        self.inViewport = inViewport
        self.hdrEnabled = hdrEnabled
        self.hdrRevision = hdrRevision
        if changed {
            self.item = item
            let name = item.fileName
            caption.stringValue = name
            toolTip = name
            setAccessibilityLabel(name)
            show(nil)
        } else if hdrFlagChanged {
            updateLayerDynamicRange(for: displayedImage)
        }
        if isHidden { isHidden = false }
        if restyle { updateAppearance() }
        if reload {
            cancelLoads()
            pixelSize = size
            loadingEnabled = enabled
            if enabled { startLoading(item, size: size) }
        }
        updateDetail()
    }

    private func startLoading(_ item: ViewerItem, size: Int) {
        previewTask = Task { @MainActor [weak self] in
            let loader = WaterfallImageLoader.shared
            if item.isNetworkFile {
                let preview = await loader.networkPreview(for: item, maxPixelSize: size)
                guard !Task.isCancelled, let self else { return }
                if let preview { self.show(preview.image) }
                self.hasPreview = preview != nil
                self.needsDetail = preview?.isFinal != true
                self.updateDetail()
            } else {
                let image = await loader.thumbnail(for: item, maxPixelSize: size)
                if !Task.isCancelled, let image { self?.show(image) }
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
            let image = await WaterfallImageLoader.shared.thumbnail(for: item, maxPixelSize: size)
            guard !Task.isCancelled, let self else { return }
            self.needsDetail = false
            self.detailTask = nil
            if let image { self.show(image) }
        }
    }

    private func show(_ image: CGImage?) {
        displayedImage = image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateLayerDynamicRange(for: image)
        face.contents = image
        placeholder.isHidden = image != nil
        CATransaction.commit()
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
        isHidden = true
        hovering = false
        item = nil
        show(nil)
    }
}
