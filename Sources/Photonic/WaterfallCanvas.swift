import AppKit
import QuartzCore
import SwiftUI

struct WaterfallCanvas: NSViewRepresentable {
    let layout: WaterfallLayoutResult
    let viewer: ViewerStore
    let selectionIndex: Int
    let pixelSize: Int
    let displayScale: CGFloat
    let loadingEnabled: Bool
    let activity: WaterfallScrollActivity
    var hdrEnabled: Bool = false
    var hdrRevision: UInt64 = 0

    func makeNSView(context: Context) -> WaterfallScrollView { WaterfallScrollView() }

    func updateNSView(_ view: WaterfallScrollView, context: Context) {
        view.configure(self)
    }

    static func dismantleNSView(_ view: WaterfallScrollView, coordinator: ()) {
        view.stopLoading()
    }
}

/// Pure Core Animation virtualized tile grid controller decoupled from `NSScrollView`
/// so scroll-step diffing, layer pooling, hover overlay, and selection updates run
/// without per-tile `NSView` overhead and remain directly testable without `NSApp`.
@MainActor
final class WaterfallTileGrid {
    struct ConfigKey: Equatable {
        let layoutID: UUID
        let pixelSize: Int
        let displayScale: CGFloat
        let loadingEnabled: Bool
        let hdrEnabled: Bool
        let hdrRevision: UInt64
    }

    let containerLayer: CALayer
    private let padding: CGFloat
    private let hoverOverlay = WaterfallHoverOverlay()
    private(set) var tiles: [String: WaterfallTile] = [:]
    private var spareTiles: [WaterfallTile] = []
    private(set) var currentVisibleTiles: [WaterfallLayoutResult.Tile] = []
    private var neededIDs = Set<String>()
    private var removedIDs: [String] = []
    private(set) var appliedConfigKey: ConfigKey?
    private(set) var appliedSelectionID: String?
    private(set) var hoveredTileID: String?
    private(set) var viewport: WaterfallViewport?
    private var currentBackingScale: CGFloat = 2.0
    private var accentCGColor = CGColor(srgbRed: 0, green: 0.478, blue: 1, alpha: 1)

    init(containerLayer: CALayer, padding: CGFloat = WaterfallScrollView.padding) {
        self.containerLayer = containerLayer
        self.padding = padding
    }

    var activeTileCount: Int { tiles.count }
    var pooledTileCount: Int { spareTiles.count }

    func setBackingScale(_ scale: CGFloat) {
        let clamped = max(scale, 1.0)
        guard clamped != currentBackingScale else { return }
        currentBackingScale = clamped
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for tile in tiles.values {
            tile.setContentsScale(clamped)
        }
        for tile in spareTiles {
            tile.setContentsScale(clamped)
        }
        if let hoveredTileID, let hovered = tiles[hoveredTileID], let item = hovered.item {
            hoverOverlay.attach(to: hovered, text: item.fileName, contentsScale: clamped)
        }
        CATransaction.commit()
    }

    func setAccentColor(_ color: CGColor) {
        accentCGColor = color
        guard let selectedID = appliedSelectionID, let tile = tiles[selectedID] else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tile.refreshAccentColor(color)
        CATransaction.commit()
    }

    func updateSelectionOnly(to nextSelectionID: String?) {
        guard appliedSelectionID != nextSelectionID else { return }
        let oldID = appliedSelectionID
        appliedSelectionID = nextSelectionID
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let oldID, let oldTile = tiles[oldID] {
            oldTile.setSelected(false, accentColor: accentCGColor)
        }
        if let nextSelectionID, let newTile = tiles[nextSelectionID] {
            newTile.setSelected(true, accentColor: accentCGColor)
        }
        CATransaction.commit()
    }

    /// Updates hover state for `layoutPoint`; returns the new tooltip text (if changed).
    @discardableResult
    func updateHover(atLayoutPoint layoutPoint: CGPoint?, in layout: WaterfallLayoutResult?, scrolling: Bool) -> (changed: Bool, toolTip: String?) {
        guard !scrolling, let layoutPoint, let layout else {
            let hadHover = hoveredTileID != nil
            clearHover()
            return (hadHover, nil)
        }
        let hit = layout.tile(at: layoutPoint)
        let nextID = hit?.id
        guard nextID != hoveredTileID else {
            return (false, hit?.item.fileName)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let oldID = hoveredTileID, let oldTile = tiles[oldID] {
            oldTile.setHovered(false, accentColor: accentCGColor)
        }
        hoveredTileID = nextID
        if let nextID, let nextTile = tiles[nextID], let item = hit?.item {
            nextTile.setHovered(true, accentColor: accentCGColor)
            hoverOverlay.attach(to: nextTile, text: item.fileName, contentsScale: currentBackingScale)
            CATransaction.commit()
            return (true, item.fileName)
        } else {
            hoverOverlay.detach()
            CATransaction.commit()
            return (true, nil)
        }
    }

    func clearHover() {
        guard hoveredTileID != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let oldID = hoveredTileID, let oldTile = tiles[oldID] {
            oldTile.setHovered(false, accentColor: accentCGColor)
        }
        hoveredTileID = nil
        hoverOverlay.detach()
        CATransaction.commit()
    }

    /// Incrementally updates visible and overscan tiles for `clipMinY` and `viewportHeight`.
    /// Returns `true` if the active viewport sample changed.
    @discardableResult
    func refresh(
        canvas: WaterfallCanvas,
        clipMinY: CGFloat,
        viewportHeight: CGFloat,
        scrolling: Bool,
        force: Bool,
        configChanged: Bool,
        nextKey: ConfigKey?
    ) -> Bool {
        guard viewportHeight > 0 else { return false }
        let exact = WaterfallViewport(canvasMinY: padding - clipMinY, isScrolling: scrolling)
        let sample = scrolling ? viewport?.moving(to: exact.canvasMinY, viewportHeight: viewportHeight) ?? exact : exact
        guard force || viewport != sample else { return false }
        viewport = sample
        if let nextKey {
            appliedConfigKey = nextKey
        }

        let visible = canvas.layout.visibleTiles(canvasMinY: sample.canvasMinY, viewportHeight: viewportHeight)
        currentVisibleTiles = visible

        neededIDs.removeAll(keepingCapacity: true)
        for tile in visible {
            neededIDs.insert(tile.id)
        }

        removedIDs.removeAll(keepingCapacity: true)
        for id in tiles.keys where !neededIDs.contains(id) {
            removedIDs.append(id)
        }

        let selection = canvas.layout.tiles.indices.contains(canvas.selectionIndex)
            ? canvas.layout.tiles[canvas.selectionIndex].id
            : nil
        appliedSelectionID = selection
        let accent = accentCGColor
        let scale = max(canvas.displayScale, 1)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for id in removedIDs {
            guard let tile = tiles.removeValue(forKey: id) else { continue }
            if hoveredTileID == id {
                hoveredTileID = nil
                hoverOverlay.detach()
            }
            tile.recycle()
            spareTiles.append(tile)
        }

        for tile in visible {
            let inViewport = sample.mayIntersect(tile.frame, height: viewportHeight)
            let isSelected = tile.id == selection

            if !configChanged, let existing = tiles[tile.id] {
                existing.updateViewportState(
                    inViewport: inViewport,
                    scrolling: scrolling,
                    selected: isSelected,
                    accentColor: accent
                )
                continue
            }

            let slot: WaterfallTile
            if let existing = tiles[tile.id] {
                slot = existing
            } else if let reused = spareTiles.popLast() {
                slot = reused
                tiles[tile.id] = slot
            } else {
                let created = WaterfallTile(contentsScale: currentBackingScale)
                containerLayer.addSublayer(created.layer)
                slot = created
                tiles[tile.id] = slot
            }

            let frame = tile.frame.offsetBy(dx: padding, dy: padding)
            // Size each tile from its actual longest rendered edge so portrait
            // photos get full Retina pixels instead of upscaling from width-only thumbnails.
            let tileLongestPixels = Int(ceil(max(tile.frame.width, tile.frame.height) * scale))
            let tilePixelSize = min(
                max(canvas.pixelSize, WaterfallImageLoader.thumbnailPixelSize(tileLongestPixels)),
                ImageCache.previewMaxPixelSize
            )
            slot.configure(
                item: tile.item,
                frame: frame,
                selected: isSelected,
                accentColor: accent,
                size: tilePixelSize,
                enabled: canvas.loadingEnabled,
                inViewport: inViewport,
                scrolling: scrolling,
                hdrEnabled: canvas.hdrEnabled,
                hdrRevision: canvas.hdrRevision
            )
        }

        while spareTiles.count > 24 {
            spareTiles.removeLast().layer.removeFromSuperlayer()
        }

        CATransaction.commit()
        return true
    }

    func tearDown() {
        clearHover()
        currentVisibleTiles.removeAll()
        appliedConfigKey = nil
        appliedSelectionID = nil
        viewport = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for tile in tiles.values {
            tile.recycle()
            tile.layer.removeFromSuperlayer()
        }
        tiles.removeAll()
        for tile in spareTiles {
            tile.recycle()
            tile.layer.removeFromSuperlayer()
        }
        spareTiles.removeAll()
        CATransaction.commit()
    }
}

private final class WaterfallAccessibilityTile: NSAccessibilityElement {
    private weak var document: WaterfallDocument?
    private let item: ViewerItem
    private let tileFrameInDocument: CGRect
    private let openHandler: @MainActor @Sendable (ViewerItem) -> Void

    @MainActor
    init(
        document: WaterfallDocument,
        item: ViewerItem,
        frameInDocument: CGRect,
        openHandler: @escaping @MainActor @Sendable (ViewerItem) -> Void
    ) {
        self.document = document
        self.item = item
        self.tileFrameInDocument = frameInDocument
        self.openHandler = openHandler
        super.init()
        setAccessibilityParent(document)
        setAccessibilityRole(.button)
        setAccessibilityLabel(item.fileName)
    }

    override func accessibilityFrame() -> NSRect {
        let document = self.document
        let rect = self.tileFrameInDocument
        return MainActor.assumeIsolated {
            guard let document, let window = document.window else { return .zero }
            let inWindow = document.convert(rect, to: nil)
            return window.convertToScreen(inWindow)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        let handler = self.openHandler
        let item = self.item
        return MainActor.assumeIsolated {
            handler(item)
            return true
        }
    }
}

private final class WaterfallDocument: NSView {
    var tileAtLayoutPoint: ((CGPoint) -> WaterfallLayoutResult.Tile?)?
    var visibleTilesProvider: (() -> [WaterfallLayoutResult.Tile])?
    var onActivateItem: ((ViewerItem) -> Void)?

    private var pressedTileID: String?
    private var cachedAccessibilityTiles: [WaterfallAccessibilityTile] = []
    private var accessibilityDirty = true

    override var isFlipped: Bool { true }
    // The document can be thousands of points tall. Only its tile sublayers draw.
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func cancelPress() {
        pressedTileID = nil
    }

    func invalidateAccessibilityChildren() {
        accessibilityDirty = true
        if !cachedAccessibilityTiles.isEmpty {
            cachedAccessibilityTiles.removeAll(keepingCapacity: true)
        }
    }

    private func tile(for event: NSEvent) -> WaterfallLayoutResult.Tile? {
        let docPoint = convert(event.locationInWindow, from: nil)
        let layoutPoint = CGPoint(
            x: docPoint.x - WaterfallScrollView.padding,
            y: docPoint.y - WaterfallScrollView.padding
        )
        return tileAtLayoutPoint?(layoutPoint)
    }

    override func mouseDown(with event: NSEvent) {
        pressedTileID = tile(for: event)?.id
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressedTileID else { return }
        if tile(for: event)?.id != pressedTileID {
            self.pressedTileID = nil
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let pressedID = pressedTileID else { return }
        pressedTileID = nil
        if let hit = tile(for: event), hit.id == pressedID {
            onActivateItem?(hit.item)
        }
    }

    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }

    override func accessibilityChildren() -> [Any]? {
        if accessibilityDirty {
            accessibilityDirty = false
            cachedAccessibilityTiles.removeAll(keepingCapacity: true)
            if let tiles = visibleTilesProvider?() {
                cachedAccessibilityTiles.reserveCapacity(tiles.count)
                let pad = WaterfallScrollView.padding
                for tile in tiles {
                    let frame = tile.frame.offsetBy(dx: pad, dy: pad)
                    cachedAccessibilityTiles.append(
                        WaterfallAccessibilityTile(
                            document: self,
                            item: tile.item,
                            frameInDocument: frame,
                            openHandler: { [weak self] item in self?.onActivateItem?(item) }
                        )
                    )
                }
            }
        }
        return cachedAccessibilityTiles
    }
}

final class WaterfallScrollView: NSScrollView {
    static let padding: CGFloat = 18
    private let document = WaterfallDocument()
    private var grid: WaterfallTileGrid!
    private var canvas: WaterfallCanvas?
    private var trackingArea: NSTrackingArea?
    private var isPointerInside = false
    private var lastTop: CGFloat?
    private var lastMovement = ContinuousClock.now
    private var settleTask: Task<Void, Never>?
    private var pendingSelection: CGRect?
    private var configuring = false
    private var lastViewportSize = CGSize.zero

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        drawsBackground = false
        contentView.wantsLayer = true
        contentView.drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        horizontalScrollElasticity = .none
        scrollerStyle = .overlay
        autohidesScrollers = true
        automaticallyAdjustsContentInsets = false
        document.wantsLayer = true
        let rootLayer = document.layer ?? {
            let created = CALayer()
            document.layer = created
            return created
        }()
        grid = WaterfallTileGrid(containerLayer: rootLayer, padding: Self.padding)

        document.tileAtLayoutPoint = { [weak self] point in
            self?.canvas?.layout.tile(at: point)
        }
        document.visibleTilesProvider = { [weak self] in
            self?.grid.currentVisibleTiles ?? []
        }
        document.onActivateItem = { [weak self] item in
            self?.canvas?.viewer.showInSingleView(item)
        }
        documentView = document
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipMoved),
            name: NSView.boundsDidChangeNotification,
            object: contentView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if trackingArea == nil {
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        synchronizeBackingScale()
        refreshAccentColor()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        synchronizeBackingScale()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAccentColor()
    }

    private func synchronizeBackingScale() {
        let scale = max(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0, 1.0)
        grid.setBackingScale(scale)
    }

    private func refreshAccentColor() {
        var resolved: CGColor = NSColor.controlAccentColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = NSColor.controlAccentColor.cgColor
        }
        grid.setAccentColor(resolved)
    }

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        guard canvas?.activity.isScrolling != true else { return }
        updateHover(atWindowPoint: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        isPointerInside = true
        guard canvas?.activity.isScrolling != true else { return }
        updateHover(atWindowPoint: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        clearHover()
    }

    private func clearHover() {
        guard grid.hoveredTileID != nil else { return }
        grid.clearHover()
        if toolTip != nil {
            toolTip = nil
        }
    }

    private func updateHoverAtCurrentPointer() {
        guard isPointerInside,
              canvas?.activity.isScrolling != true,
              let window else {
            return
        }
        let windowPoint = window.mouseLocationOutsideOfEventStream
        let localPoint = convert(windowPoint, from: nil)
        guard bounds.contains(localPoint) else {
            isPointerInside = false
            clearHover()
            return
        }
        updateHover(atWindowPoint: windowPoint)
    }

    private func updateHover(atWindowPoint windowPoint: CGPoint) {
        guard let canvas, !canvas.activity.isScrolling else {
            clearHover()
            return
        }
        let docPoint = document.convert(windowPoint, from: nil)
        let layoutPoint = CGPoint(x: docPoint.x - Self.padding, y: docPoint.y - Self.padding)
        let result = grid.updateHover(atLayoutPoint: layoutPoint, in: canvas.layout, scrolling: false)
        if result.changed, toolTip != result.toolTip {
            toolTip = result.toolTip
        }
    }

    func configure(_ next: WaterfallCanvas) {
        configuring = true
        defer { configuring = false }
        let old = canvas
        let oldSelection = old.flatMap { selectedTile(in: $0) }
        let selection = selectedTile(in: next)
        let clip = contentView.bounds
        let top = clip.minY - Self.padding
        let wasVisible = oldSelection.map { $0.frame.maxY >= top && $0.frame.minY < top + clip.height } ?? false
        let widthChanged = old?.layout.itemWidth != next.layout.itemWidth
        let extentChanged = old?.layout.contentSize != next.layout.contentSize

        let nextKey = WaterfallTileGrid.ConfigKey(
            layoutID: next.layout.id,
            pixelSize: next.pixelSize,
            displayScale: next.displayScale,
            loadingEnabled: next.loadingEnabled,
            hdrEnabled: next.hdrEnabled,
            hdrRevision: next.hdrRevision
        )
        let configChanged = grid.appliedConfigKey != nextKey
        let selectionChanged = grid.appliedSelectionID != selection?.id

        canvas = next
        let size = CGSize(
            width: next.layout.contentSize.width + Self.padding * 2,
            height: next.layout.contentSize.height + Self.padding + 104
        )
        if document.frame.size != size { document.setFrameSize(size) }

        if oldSelection?.id != selection?.id || widthChanged || (wasVisible && oldSelection?.frame != selection?.frame) {
            pendingSelection = selection?.frame
        } else if extentChanged, let old,
                  let anchor = old.layout.visibleTiles(canvasMinY: -top, viewportHeight: clip.height)
                    .first(where: { $0.frame.maxY >= top }),
                  let new = next.layout.tile(forID: anchor.id) {
            // When remote dimensions arrive, hold the same photo under the viewport.
            scroll(toY: clip.minY + new.frame.minY - anchor.frame.minY)
        }
        revealPendingSelection()

        if configChanged {
            refresh(scrolling: next.activity.isScrolling, force: true, configChanged: true, nextKey: nextKey)
        } else if selectionChanged {
            grid.updateSelectionOnly(to: selection?.id)
            refresh(scrolling: next.activity.isScrolling, force: false, configChanged: false, nextKey: nextKey)
        } else if grid.viewport == nil {
            refresh(scrolling: next.activity.isScrolling, force: true, configChanged: false, nextKey: nextKey)
        }
    }

    override func layout() {
        super.layout()
        revealPendingSelection()
        if lastViewportSize != contentView.bounds.size {
            lastViewportSize = contentView.bounds.size
            refresh(
                scrolling: canvas?.activity.isScrolling == true,
                force: true,
                configChanged: false,
                nextKey: grid.appliedConfigKey
            )
        }
    }

    private func selectedTile(in canvas: WaterfallCanvas) -> WaterfallLayoutResult.Tile? {
        canvas.layout.tiles.indices.contains(canvas.selectionIndex) ? canvas.layout.tiles[canvas.selectionIndex] : nil
    }

    private func revealPendingSelection() {
        guard let frame = pendingSelection, contentView.bounds.height > 0 else { return }
        pendingSelection = nil
        scroll(toY: frame.midY + Self.padding - contentView.bounds.height / 2)
    }

    private func scroll(toY y: CGFloat) {
        let maximum = max(0, document.frame.height - contentView.bounds.height)
        contentView.scroll(to: CGPoint(x: 0, y: min(max(0, y), maximum)))
        reflectScrolledClipView(contentView)
    }

    @objc private func clipMoved() {
        guard !configuring, let canvas, lastTop != contentView.bounds.minY else { return }
        lastMovement = .now
        document.cancelPress()
        if grid.hoveredTileID != nil {
            clearHover()
        }
        canvas.activity.isScrolling = true
        refresh(scrolling: true, force: false, configChanged: false, nextKey: grid.appliedConfigKey)
        guard settleTask == nil else { return }
        settleTask = Task { @MainActor [weak self] in
            while let self {
                let deadline = self.lastMovement.advanced(by: .milliseconds(140))
                if ContinuousClock.now >= deadline {
                    self.settleTask = nil
                    self.canvas?.activity.isScrolling = false
                    self.refresh(
                        scrolling: false,
                        force: true,
                        configChanged: false,
                        nextKey: self.grid.appliedConfigKey
                    )
                    self.updateHoverAtCurrentPointer()
                    return
                }
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            }
        }
    }

    private func refresh(
        scrolling: Bool,
        force: Bool,
        configChanged: Bool,
        nextKey: WaterfallTileGrid.ConfigKey?
    ) {
        guard let canvas, contentView.bounds.height > 0 else { return }
        let bounds = contentView.bounds
        lastTop = bounds.minY
        let didChange = grid.refresh(
            canvas: canvas,
            clipMinY: bounds.minY,
            viewportHeight: bounds.height,
            scrolling: scrolling,
            force: force,
            configChanged: configChanged,
            nextKey: nextKey
        )
        if didChange {
            document.invalidateAccessibilityChildren()
            if grid.hoveredTileID == nil, toolTip != nil {
                toolTip = nil
            }
            if !scrolling {
                updateHoverAtCurrentPointer()
            }
        }
    }

    func stopLoading() {
        settleTask?.cancel()
        settleTask = nil
        if toolTip != nil { toolTip = nil }
        document.cancelPress()
        document.invalidateAccessibilityChildren()
        canvas?.activity.isScrolling = false
        canvas = nil
        grid.tearDown()
    }
}
