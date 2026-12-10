import AppKit
import SwiftUI

struct WaterfallView: View {
    let isSizeAdjustmentActive: Bool

    @EnvironmentObject private var viewer: ViewerStore
    @ObservedObject private var hdrSettings = HDRDisplaySettings.shared
    @Environment(\.displayScale) private var displayScale
    @State private var aspectRatios: [String: CGFloat] = [:]
    @State private var scrollActivity = WaterfallScrollActivity()
    @State private var isResizing = false
    @State private var resizeTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - 2 * WaterfallScrollView.padding)
            let layout = WaterfallLayoutResult(items: viewer.items, availableWidth: width,
                                              preferredWidth: viewer.waterfallImageSize,
                                              aspectRatios: aspectRatios, spacing: 12)
            let pixels = WaterfallImageLoader.thumbnailPixelSize(Int(ceil(layout.itemWidth * displayScale)))
            WaterfallCanvas(layout: layout, viewer: viewer, selectionIndex: viewer.currentIndex,
                            pixelSize: pixels,
                            displayScale: displayScale,
                            loadingEnabled: !isSizeAdjustmentActive && !isResizing, activity: scrollActivity,
                            hdrEnabled: hdrSettings.isEffectivelyEnabled,
                            hdrRevision: hdrSettings.revision)
                .onChange(of: geometry.size) { _, _ in deferThumbnailLoading() }
                .onChange(of: pixels) { _, _ in
                    if !isSizeAdjustmentActive { deferThumbnailLoading() }
                }
                .onChange(of: viewer.waterfallNavigationCommand) { _, command in
                    if let command, let next = layout.destination(from: viewer.currentItem, moving: command.direction) {
                        viewer.selectInWaterfall(next)
                    }
                }
        }
        .ignoresSafeArea()
        .onDisappear {
            resizeTask?.cancel()
            isResizing = false
        }
        .task(id: viewer.items) {
            let ratios = await WaterfallImageLoader.shared.aspectRatios(for: viewer.items)
            while scrollActivity.isScrolling {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            aspectRatios = ratios
        }
    }
    private func deferThumbnailLoading() {
        isResizing = true
        resizeTask?.cancel()
        resizeTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            isResizing = false
        }
    }
}

@MainActor
final class WaterfallScrollActivity {
    var isScrolling = false
}

struct WaterfallViewport: Equatable {
    let canvasMinY: CGFloat
    let isScrolling: Bool

    private func movementThreshold(height: CGFloat) -> CGFloat {
        min(64, max(48, height / 16))
    }

    func mayIntersect(_ frame: CGRect, height: CGFloat) -> Bool {
        let margin = isScrolling ? movementThreshold(height: height) : 0
        return frame.maxY >= -canvasMinY - margin && frame.minY <= -canvasMinY + height + margin
    }

    func moving(to minY: CGFloat, viewportHeight: CGFloat) -> Self {
        // Move the loaded window before the actual viewport reaches its overscan edge.
        guard !isScrolling || abs(minY - canvasMinY) >= movementThreshold(height: viewportHeight) else { return self }
        return Self(canvasMinY: minY, isScrolling: true)
    }
}

@MainActor
struct WaterfallLayoutResult {
    struct Tile: Identifiable {
        let item: ViewerItem
        let height: CGFloat
        let centerY: CGFloat
        let frame: CGRect

        var id: String { item.id }
    }

    let columns: [[Tile]]
    let itemWidth: CGFloat
    let contentSize: CGSize
    let tiles: [Tile]

    func visibleTiles(canvasMinY: CGFloat, viewportHeight: CGFloat) -> [Tile] {
        let overscan = max(256, viewportHeight / 2)
        let top = -canvasMinY - overscan
        let bottom = -canvasMinY + viewportHeight + overscan
        var visible: [Tile] = []
        for column in columns {
            var low = 0
            var high = column.count
            while low < high {
                let mid = low + (high - low) / 2
                if column[mid].frame.maxY < top {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            for tile in column[low...] {
                if tile.frame.minY > bottom { break }
                visible.append(tile)
            }
        }
        return visible
    }

    func destination(
        from currentItem: ViewerItem?,
        moving direction: WaterfallNavigationDirection
    ) -> ViewerItem? {
        guard let currentItem,
              let columnIndex = columns.firstIndex(where: { column in
                  column.contains { $0.item == currentItem }
              }),
              let rowIndex = columns[columnIndex].firstIndex(where: { $0.item == currentItem }) else {
            return columns.first?.first?.item
        }

        switch direction {
        case .up:
            guard rowIndex > 0 else { return nil }
            return columns[columnIndex][rowIndex - 1].item
        case .down:
            guard rowIndex + 1 < columns[columnIndex].count else { return nil }
            return columns[columnIndex][rowIndex + 1].item
        case .left, .right:
            let neighborIndex = direction == .left ? columnIndex - 1 : columnIndex + 1
            guard columns.indices.contains(neighborIndex) else { return nil }
            let currentCenter = columns[columnIndex][rowIndex].centerY
            return columns[neighborIndex]
                .min { abs($0.centerY - currentCenter) < abs($1.centerY - currentCenter) }?
                .item
        }
    }

    init(
        items: [ViewerItem],
        availableWidth: CGFloat,
        preferredWidth: Double,
        aspectRatios: [String: CGFloat],
        spacing: CGFloat
    ) {
        let requestedWidth = min(max(CGFloat(preferredWidth), 1), availableWidth)
        let columnCount = max(1, Int((availableWidth + spacing) / (requestedWidth + spacing)))
        var columnHeights = Array(repeating: CGFloat.zero, count: columnCount)
        var tiles: [Tile] = []
        tiles.reserveCapacity(items.count)
        var placedColumns = Array(repeating: [Tile](), count: columnCount)
        let inset = max(0, (availableWidth - CGFloat(columnCount) * requestedWidth - CGFloat(columnCount - 1) * spacing) / 2)

        for item in items {
            let column = columnHeights.indices.min { columnHeights[$0] < columnHeights[$1] } ?? 0
            let aspectRatio = min(max(aspectRatios[item.id] ?? 4 / 3, 0.45), 2.8)
            let itemHeight = requestedWidth / aspectRatio
            let tile = Tile(
                item: item,
                height: itemHeight,
                centerY: columnHeights[column] + itemHeight / 2,
                frame: CGRect(x: inset + CGFloat(column) * (requestedWidth + spacing),
                              y: columnHeights[column], width: requestedWidth, height: itemHeight)
            )
            tiles.append(tile)
            placedColumns[column].append(tile)
            columnHeights[column] += itemHeight + spacing
        }

        self.tiles = tiles
        columns = placedColumns
        itemWidth = requestedWidth
        contentSize = CGSize(width: availableWidth, height: max(0, (columnHeights.max() ?? 0) - spacing))
    }
}
