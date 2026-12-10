import AppKit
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

private final class WaterfallDocument: NSView {
    override var isFlipped: Bool { true }
    // The document can be thousands of points tall. Only its tile layers draw.
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
}

final class WaterfallScrollView: NSScrollView {
    static let padding: CGFloat = 18
    private let document = WaterfallDocument()
    private var canvas: WaterfallCanvas?
    private var buttons: [String: WaterfallTileButton] = [:]
    private var spareButtons: [WaterfallTileButton] = []
    private var viewport: WaterfallViewport?
    private var lastTop: CGFloat?
    private var lastMovement = ContinuousClock.now
    private var settleTask: Task<Void, Never>?
    private var pendingSelection: CGRect?
    private var configuring = false
    private var lastViewportSize = CGSize.zero

    init() {
        super.init(frame: .zero)
        drawsBackground = false
        contentView.drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        horizontalScrollElasticity = .none
        scrollerStyle = .overlay
        autohidesScrollers = true
        automaticallyAdjustsContentInsets = false
        document.wantsLayer = true
        documentView = document
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipMoved),
                                               name: NSView.boundsDidChangeNotification, object: contentView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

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
        canvas = next
        let size = CGSize(width: next.layout.contentSize.width + Self.padding * 2,
                          height: next.layout.contentSize.height + Self.padding + 104)
        if document.frame.size != size { document.setFrameSize(size) }

        if oldSelection?.id != selection?.id || widthChanged || (wasVisible && oldSelection?.frame != selection?.frame) {
            pendingSelection = selection?.frame
        } else if extentChanged, let old,
                  let anchor = old.layout.visibleTiles(canvasMinY: -top, viewportHeight: clip.height)
                    .first(where: { $0.frame.maxY >= top }),
                  let new = next.layout.tiles.first(where: { $0.id == anchor.id }) {
            // When remote dimensions arrive, hold the same photo under the viewport.
            scroll(toY: clip.minY + new.frame.minY - anchor.frame.minY)
        }
        revealPendingSelection()
        refresh(scrolling: next.activity.isScrolling, force: true)
    }

    override func layout() {
        super.layout()
        revealPendingSelection()
        if lastViewportSize != contentView.bounds.size {
            lastViewportSize = contentView.bounds.size
            refresh(scrolling: canvas?.activity.isScrolling == true, force: true)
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
        canvas.activity.isScrolling = true
        refresh(scrolling: true, force: false)
        guard settleTask == nil else { return }
        settleTask = Task { @MainActor [weak self] in
            while let self {
                let deadline = self.lastMovement.advanced(by: .milliseconds(140))
                if ContinuousClock.now >= deadline {
                    self.settleTask = nil
                    self.canvas?.activity.isScrolling = false
                    self.refresh(scrolling: false, force: true)
                    return
                }
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            }
        }
    }

    private func refresh(scrolling: Bool, force: Bool) {
        guard let canvas, contentView.bounds.height > 0 else { return }
        let bounds = contentView.bounds
        lastTop = bounds.minY
        let exact = WaterfallViewport(canvasMinY: Self.padding - bounds.minY, isScrolling: scrolling)
        let sample = scrolling ? viewport?.moving(to: exact.canvasMinY, viewportHeight: bounds.height) ?? exact : exact
        guard force || viewport != sample else { return }
        viewport = sample

        let tiles = canvas.layout.visibleTiles(canvasMinY: sample.canvasMinY, viewportHeight: bounds.height)
        let needed = Set(tiles.map(\.id))
        let selection = selectedTile(in: canvas)?.id
        for (id, button) in buttons where !needed.contains(id) {
            buttons.removeValue(forKey: id)
            button.recycle()
            spareButtons.append(button)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for tile in tiles {
            let button: WaterfallTileButton
            if let existing = buttons[tile.id] {
                button = existing
            } else {
                button = spareButtons.popLast() ?? WaterfallTileButton()
                buttons[tile.id] = button
                if button.superview == nil { document.addSubview(button) }
            }
            let frame = tile.frame.offsetBy(dx: Self.padding, dy: Self.padding)
            if button.frame != frame { button.frame = frame }
            // Size each tile from its actual longest rendered edge so portrait
            // photos get full Retina pixels instead of upscaling from width-only thumbnails.
            let tileLongestPixels = Int(ceil(max(tile.frame.width, tile.frame.height) * max(canvas.displayScale, 1)))
            let tilePixelSize = min(
                max(canvas.pixelSize, WaterfallImageLoader.thumbnailPixelSize(tileLongestPixels)),
                ImageCache.previewMaxPixelSize
            )
            button.configure(item: tile.item, viewer: canvas.viewer, selected: tile.id == selection,
                             size: tilePixelSize, enabled: canvas.loadingEnabled,
                             inViewport: sample.mayIntersect(tile.frame, height: bounds.height), scrolling: scrolling,
                             hdrEnabled: canvas.hdrEnabled, hdrRevision: canvas.hdrRevision)
        }
        while spareButtons.count > 16 { spareButtons.removeLast().removeFromSuperview() }
        CATransaction.commit()
    }

    func stopLoading() {
        settleTask?.cancel()
        settleTask = nil
        canvas?.activity.isScrolling = false
        canvas = nil
        for button in buttons.values {
            button.recycle()
            button.removeFromSuperview()
        }
        buttons.removeAll()
        for button in spareButtons {
            button.recycle()
            button.removeFromSuperview()
        }
        spareButtons.removeAll()
    }
}
