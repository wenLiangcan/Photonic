import Foundation

/// Process-wide admission control for the transient bitmaps that a decode
/// allocates on its way to the final cached image: ImageIO's decoded raster,
/// the full-size working buffer, the scaled buffer, and rotation buffers.
///
/// Photonic decodes on several independent queues (selected and background
/// previews, details, and waterfall thumbnails). Without a shared budget,
/// concurrent 24–100MP decodes can each hold hundreds of MiB of intermediates
/// at once. Callers reserve their estimated peak before allocating and wait
/// until it fits. Small decodes that fit in remaining headroom are admitted
/// without head-of-line blocking behind a large queued decode (bounded so
/// large decodes never starve), and a single request larger than the whole
/// budget is admitted once nothing else holds a reservation.
final class DecodeMemoryBudget: @unchecked Sendable {
    static let shared = DecodeMemoryBudget(limitBytes: defaultLimitBytes)

    /// 1/32 of physical memory, clamped to 256 MiB...512 MiB: keeps 8 GB
    /// machines tight while allowing parallel waterfall decodes on 16+ GB Macs.
    static var defaultLimitBytes: Int {
        let physical = Int(clamping: ProcessInfo.processInfo.physicalMemory)
        return min(max(physical / 32, 256 * 1024 * 1024), 512 * 1024 * 1024)
    }

    private struct Waiter {
        let ticket: UInt64
        let bytes: Int
        var bypassCount: Int = 0
    }

    private static let maxHeadBypasses = 4

    final class Reservation: @unchecked Sendable {
        private weak var budget: DecodeMemoryBudget?
        private let lock = NSLock()
        private var bytes: Int
        private var isReleased = false

        fileprivate init(budget: DecodeMemoryBudget, bytes: Int) {
            self.budget = budget
            self.bytes = bytes
        }

        deinit {
            release()
        }

        var reservedBytes: Int {
            lock.withLock { isReleased ? 0 : bytes }
        }

        /// Raises the reservation without waiting. Growing never blocks, so a
        /// decode that already holds memory cannot deadlock against others.
        func grow(to newBytes: Int) {
            let delta: Int? = lock.withLock {
                guard !isReleased, newBytes > bytes else { return nil }
                let delta = newBytes - bytes
                bytes = newBytes
                return delta
            }
            if let delta { budget?.add(delta) }
        }

        /// Adjusts the reservation to reflect actual decoded dimensions or
        /// freed intermediate buffers without blocking. Shrinking wakes waiters.
        func update(to newBytes: Int) {
            let clamped = max(0, newBytes)
            let delta: Int? = lock.withLock {
                guard !isReleased, clamped != bytes else { return nil }
                let delta = clamped - bytes
                bytes = clamped
                return delta
            }
            guard let delta else { return }
            if delta > 0 {
                budget?.add(delta)
            } else {
                budget?.releaseBytes(-delta)
            }
        }

        func release() {
            let released: Int? = lock.withLock {
                guard !isReleased else { return nil }
                isReleased = true
                return bytes
            }
            if let released { budget?.remove(released) }
        }
    }

    let limitBytes: Int
    private let condition = NSCondition()
    private var reserved = 0
    private var activeReservations = 0
    private var waitQueue: [Waiter] = []
    private var nextTicket: UInt64 = 0

    init(limitBytes: Int) {
        self.limitBytes = max(1, limitBytes)
    }

    var reservedBytes: Int {
        condition.withLock { reserved }
    }

    var activeReservationCount: Int {
        condition.withLock { activeReservations }
    }

    /// Wakes waiting threads immediately (e.g. after cancelling a queued operation).
    func wakeWaiters() {
        condition.withLock {
            if !waitQueue.isEmpty {
                condition.broadcast()
            }
        }
    }

    /// Blocks the calling worker thread until `bytes` fit within the budget.
    /// Returns `nil` if `isCancelled` becomes true while waiting.
    func reserve(_ bytes: Int, isCancelled: () -> Bool = { false }) -> Reservation? {
        let bytes = max(0, bytes)
        condition.lock()
        defer { condition.unlock() }

        if isCancelled() { return nil }

        // Fast path: no contention (or small request that fits without starving the head).
        if canAdmitImmediately(bytes: bytes) {
            reserved += bytes
            activeReservations += 1
            return Reservation(budget: self, bytes: bytes)
        }

        let ticket = nextTicket
        nextTicket &+= 1
        waitQueue.append(Waiter(ticket: ticket, bytes: bytes))

        while true {
            if isCancelled() {
                waitQueue.removeAll { $0.ticket == ticket }
                if !waitQueue.isEmpty { condition.broadcast() }
                return nil
            }
            if let index = waitQueue.firstIndex(where: { $0.ticket == ticket }) {
                let isHead = index == 0
                let fits = activeReservations == 0 || reserved + bytes <= limitBytes
                let canBypass = !isHead
                    && reserved + bytes <= limitBytes
                    && waitQueue[0].bypassCount < Self.maxHeadBypasses
                if (isHead && fits) || canBypass {
                    if canBypass {
                        waitQueue[0].bypassCount += 1
                    }
                    waitQueue.remove(at: index)
                    reserved += bytes
                    activeReservations += 1
                    if !waitQueue.isEmpty { condition.broadcast() }
                    return Reservation(budget: self, bytes: bytes)
                }
            }
            // Short timed wait keeps cancellation responsive even if the caller
            // does not invoke `wakeWaiters()`.
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.01))
        }
    }

    private func canAdmitImmediately(bytes: Int) -> Bool {
        if waitQueue.isEmpty {
            return activeReservations == 0 || reserved + bytes <= limitBytes
        }
        if reserved + bytes <= limitBytes, waitQueue[0].bypassCount < Self.maxHeadBypasses {
            waitQueue[0].bypassCount += 1
            return true
        }
        return false
    }

    fileprivate func add(_ bytes: Int) {
        condition.withLock { reserved += bytes }
    }

    fileprivate func releaseBytes(_ bytes: Int) {
        condition.withLock {
            reserved = max(0, reserved - bytes)
            if !waitQueue.isEmpty {
                condition.broadcast()
            }
        }
    }

    fileprivate func remove(_ bytes: Int) {
        condition.withLock {
            reserved = max(0, reserved - bytes)
            activeReservations = max(0, activeReservations - 1)
            if !waitQueue.isEmpty {
                condition.broadcast()
            }
        }
    }
}
