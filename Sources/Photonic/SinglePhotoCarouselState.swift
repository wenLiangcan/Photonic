import CoreGraphics
import Foundation

struct CarouselPage: Identifiable, Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let epoch: Int
        let slot: Int
        let itemID: String
    }

    let epoch: Int
    let slot: Int
    let item: ViewerItem

    var id: ID { ID(epoch: epoch, slot: slot, itemID: item.id) }
}

/// Pure state machine governing the virtual horizontal strip of single-view
/// photos. Retains outgoing pages during rapid-fire navigation so visible
/// photos never pop out mid-flight, then prunes back to [-1, 0, +1] on settle.
struct SinglePhotoCarouselState: Equatable, Sendable {
    static let pageSpacing: CGFloat = 28
    static let maxRetainedRadius = 3

    private(set) var epoch = 0
    private(set) var center = 0
    private(set) var pages: [CarouselPage] = []

    /// Synchronizes the strip with `items[currentIndex]`.
    /// Returns `true` when the strip stepped smoothly to an adjacent slot, or
    /// `false` when it reset immediately (initial open, folder change, jump).
    @discardableResult
    mutating func synchronize(
        items: [ViewerItem],
        currentIndex: Int,
        direction: PagingDirection?
    ) -> Bool {
        guard !items.isEmpty, items.indices.contains(currentIndex) else {
            pages = []
            center = 0
            return false
        }

        guard !pages.isEmpty, let direction, items.count > 1 else {
            epoch &+= 1
            center = 0
            pages = settledWindow(items: items, currentIndex: currentIndex)
            return false
        }

        center += direction == .forward ? 1 : -1

        let required = settledWindow(items: items, currentIndex: currentIndex)
        var bySlot: [Int: CarouselPage] = [:]
        bySlot.reserveCapacity(pages.count + required.count)

        let minSlot = center - Self.maxRetainedRadius
        let maxSlot = center + Self.maxRetainedRadius
        for page in pages where page.epoch == epoch && page.slot >= minSlot && page.slot <= maxSlot {
            bySlot[page.slot] = page
        }
        for page in required {
            bySlot[page.slot] = page
        }

        pages = bySlot.values.sorted { $0.slot < $1.slot }
        return true
    }

    /// Prunes trailing outgoing pages once the strip spring finishes settling.
    mutating func pruneAfterSettle(items: [ViewerItem], currentIndex: Int) {
        guard !items.isEmpty, items.indices.contains(currentIndex) else {
            pages = []
            return
        }
        pages = settledWindow(items: items, currentIndex: currentIndex)
    }

    /// Returns unique neighboring URLs prioritized by proximity and travel
    /// direction so rapid navigation and trackpad peeks hit RAM immediately.
    static func prefetchURLs(
        items: [ViewerItem],
        currentIndex: Int,
        direction: PagingDirection?
    ) -> [URL] {
        let count = items.count
        guard count > 1, items.indices.contains(currentIndex) else { return [] }
        let offsets = direction == .backward ? [-1, 1, -2, 2] : [1, -1, 2, -2]
        var seen: Set<URL> = [items[currentIndex].url]
        var result: [URL] = []
        result.reserveCapacity(min(offsets.count, count - 1))
        for offset in offsets {
            let index = ((currentIndex + offset) % count + count) % count
            let url = items[index].url
            if seen.insert(url).inserted {
                result.append(url)
            }
        }
        return result
    }

    /// Converts release velocity in pages/sec into the normalized initial
    /// velocity SwiftUI's `interpolatingSpring` expects, clamped below the
    /// critical frequency so critically damped springs never overshoot.
    static func normalizedSpringVelocity(
        pageVelocity: Double,
        remainingPages: Double
    ) -> Double {
        guard abs(remainingPages) >= 0.02 else { return 0 }
        let normalized = pageVelocity / remainingPages
        return min(max(normalized, -6), 10)
    }

    private func settledWindow(items: [ViewerItem], currentIndex: Int) -> [CarouselPage] {
        let count = items.count
        let radius = count > 1 ? 1 : 0
        return (-radius...radius).map { distance in
            let index = ((currentIndex + distance) % count + count) % count
            return CarouselPage(epoch: epoch, slot: center + distance, item: items[index])
        }
    }
}

enum HorizontalSwipeOutcome: Equatable, Sendable {
    case next(velocityPagesPerSecond: Double)
    case previous(velocityPagesPerSecond: Double)
    case cancel(velocityPagesPerSecond: Double)
}

enum HorizontalSwipeUpdate: Equatable, Sendable {
    case passThrough
    case dragging(offset: Double)
    case ended(HorizontalSwipeOutcome)
    case consumedMomentum
}

/// Tracks two-finger trackpad horizontal swipes with axis locking, 1:1 visual
/// tracking, rubber-banding, velocity smoothing, and Apple-style momentum
/// projection for commit/cancel handoff.
struct HorizontalSwipeTracker: Sendable {
    enum Phase: Equatable, Sendable {
        case mayBegin
        case began
        case changed
        case ended
        case cancelled
        case none
    }

    private enum AxisLock: Sendable {
        case undecided
        case horizontal
        case vertical
    }

    private var axisLock: AxisLock = .undecided
    private var suppressMomentum = false
    private var initialDeltaX = 0.0
    private var initialDeltaY = 0.0
    private var pendingVisualDeltaX = 0.0
    private var rawOffset = 0.0
    private var velocity = 0.0
    private var hasVelocitySample = false
    private var lastSampleTime: TimeInterval?

    var isTrackingHorizontal: Bool { axisLock == .horizontal }

    mutating func reset() {
        axisLock = .undecided
        suppressMomentum = false
        initialDeltaX = 0
        initialDeltaY = 0
        pendingVisualDeltaX = 0
        rawOffset = 0
        velocity = 0
        hasVelocitySample = false
        lastSampleTime = nil
    }

    mutating func process(
        deltaX: Double,
        deltaY: Double,
        isDirectionInverted: Bool,
        phase: Phase,
        momentumPhase: Phase,
        timestamp: TimeInterval,
        viewportWidth: Double,
        canNavigate: Bool
    ) -> HorizontalSwipeUpdate {
        if momentumPhase != .none {
            let isHorizontalDominant = abs(deltaX) > max(abs(deltaY) * 1.15, 0.01)
            let shouldConsume = suppressMomentum || isHorizontalDominant
            if momentumPhase == .ended || momentumPhase == .cancelled {
                suppressMomentum = false
            }
            return shouldConsume ? .consumedMomentum : .passThrough
        }

        if phase == .began || phase == .mayBegin {
            axisLock = .undecided
            suppressMomentum = false
            initialDeltaX = 0
            initialDeltaY = 0
            pendingVisualDeltaX = 0
            rawOffset = 0
            velocity = 0
            hasVelocitySample = false
            lastSampleTime = timestamp
        }

        let visualDeltaX = isDirectionInverted ? deltaX : -deltaX
        let stride = max(viewportWidth, 1) + Double(SinglePhotoCarouselState.pageSpacing)

        if phase == .ended || phase == .cancelled {
            let wasHorizontal = axisLock == .horizontal
            let offsetAtEnd = effectiveDragOffset(stride: stride, canNavigate: canNavigate)
            let releaseVelocity = effectiveReleaseVelocity(at: timestamp)
            axisLock = .undecided
            initialDeltaX = 0
            initialDeltaY = 0
            pendingVisualDeltaX = 0
            rawOffset = 0
            velocity = 0
            hasVelocitySample = false
            lastSampleTime = nil

            guard wasHorizontal else { return .passThrough }
            suppressMomentum = true

            if phase == .cancelled || !canNavigate {
                return .ended(.cancel(velocityPagesPerSecond: -releaseVelocity / stride))
            }
            return .ended(decideOutcome(
                effectiveOffset: offsetAtEnd,
                velocity: releaseVelocity,
                stride: stride
            ))
        }

        if axisLock == .undecided {
            initialDeltaX += abs(deltaX)
            initialDeltaY += abs(deltaY)
            pendingVisualDeltaX += visualDeltaX

            guard initialDeltaX >= 2.5 || initialDeltaY >= 2.5 else {
                return abs(deltaX) > max(abs(deltaY) * 1.15, 0.01) ? .consumedMomentum : .passThrough
            }

            if initialDeltaX > initialDeltaY * 1.15 {
                axisLock = .horizontal
                let accumulated = pendingVisualDeltaX
                pendingVisualDeltaX = 0
                rawOffset += accumulated
                updateVelocity(visualDeltaX: accumulated, timestamp: timestamp)
                return .dragging(offset: effectiveDragOffset(stride: stride, canNavigate: canNavigate))
            } else {
                axisLock = .vertical
                pendingVisualDeltaX = 0
                return .passThrough
            }
        }

        guard axisLock == .horizontal else { return .passThrough }

        rawOffset += visualDeltaX
        updateVelocity(visualDeltaX: visualDeltaX, timestamp: timestamp)
        return .dragging(offset: effectiveDragOffset(stride: stride, canNavigate: canNavigate))
    }

    private mutating func updateVelocity(visualDeltaX: Double, timestamp: TimeInterval) {
        if let lastSampleTime {
            let dt = timestamp - lastSampleTime
            if dt > 0.001 && dt < 0.15 {
                let instant = visualDeltaX / dt
                velocity = hasVelocitySample ? (velocity * 0.35 + instant * 0.65) : instant
                hasVelocitySample = true
            } else if dt >= 0.15 {
                velocity = 0
                hasVelocitySample = false
            }
        }
        lastSampleTime = timestamp
    }

    private func effectiveReleaseVelocity(at timestamp: TimeInterval) -> Double {
        guard let lastSampleTime, timestamp - lastSampleTime <= 0.075 else { return 0 }
        return velocity
    }

    private func effectiveDragOffset(stride: Double, canNavigate: Bool) -> Double {
        if !canNavigate {
            return Self.rubberBand(rawOffset, dimension: max(stride * 0.22, 80))
        }
        let freeLimit = stride * 0.92
        let overflow = abs(rawOffset) - freeLimit
        guard overflow > 0 else { return rawOffset }
        let resisted = Self.rubberBand(overflow, dimension: stride * 0.35)
        return rawOffset < 0 ? -(freeLimit + resisted) : (freeLimit + resisted)
    }

    private func decideOutcome(
        effectiveOffset: Double,
        velocity: Double,
        stride: Double
    ) -> HorizontalSwipeOutcome {
        let deceleration = 0.992
        let projectedTravel = (velocity / 1000.0) * deceleration / (1.0 - deceleration)
        let projectedOffset = effectiveOffset + projectedTravel
        let commitDistance = min(max(stride * 0.22, 110), 260)
        let pageVelocity = -velocity / stride

        if projectedOffset <= -commitDistance && velocity <= 120 {
            return .next(velocityPagesPerSecond: pageVelocity)
        }
        if projectedOffset >= commitDistance && velocity >= -120 {
            return .previous(velocityPagesPerSecond: pageVelocity)
        }
        return .cancel(velocityPagesPerSecond: pageVelocity)
    }

    private static func rubberBand(_ overshoot: Double, dimension: Double, constant: Double = 0.55) -> Double {
        guard dimension > 0 else { return 0 }
        let magnitude = abs(overshoot)
        let resisted = (magnitude * dimension * constant) / (dimension + constant * magnitude)
        return overshoot < 0 ? -resisted : resisted
    }
}
