import Foundation

/// Deterministic, strictly enforced LRU memory cache keyed by exact byte cost.
/// Unlike `NSCache`, whose `totalCostLimit` is only an advisory hint on macOS,
/// `MemoryBudgetCache` guarantees `totalBytes <= maxBytes` after every mutation.
final class MemoryBudgetCache<Key: Hashable, Value> {
    private final class Node {
        let key: Key
        var value: Value
        var cost: Int
        var prev: Node?
        var next: Node?

        init(key: Key, value: Value, cost: Int) {
            self.key = key
            self.value = value
            self.cost = cost
        }
    }

    private var nodes: [Key: Node] = [:]
    private var head: Node? // Most recently used
    private var tail: Node? // Least recently used

    private(set) var maxBytes: Int
    private(set) var maxCount: Int
    private(set) var totalBytes = 0

    var count: Int { nodes.count }

    init(maxBytes: Int, maxCount: Int = .max) {
        self.maxBytes = max(0, maxBytes)
        self.maxCount = max(0, maxCount)
    }

    deinit {
        removeAll()
    }

    func value(forKey key: Key) -> Value? {
        guard let node = nodes[key] else { return nil }
        moveToHead(node)
        return node.value
    }

    func peekValue(forKey key: Key) -> Value? {
        nodes[key]?.value
    }

    /// Inserts `value` with exact byte `cost`, evicting least-recently-used
    /// entries until `totalBytes <= maxBytes` and `count <= maxCount`.
    /// Entries larger than `maxBytes` are not retained (any existing entry is removed).
    func insert(_ value: Value, forKey key: Key, cost: Int) {
        let normalizedCost = max(1, cost)
        if let existing = nodes[key] {
            removeNode(existing)
        }
        guard maxBytes > 0, maxCount > 0, normalizedCost <= maxBytes else {
            return
        }

        let node = Node(key: key, value: value, cost: normalizedCost)
        nodes[key] = node
        insertAtHead(node)
        totalBytes += normalizedCost
        evictIfNeeded()
    }

    @discardableResult
    func removeValue(forKey key: Key) -> Value? {
        guard let node = nodes[key] else { return nil }
        removeNode(node)
        return node.value
    }

    func setLimits(maxBytes: Int, maxCount: Int? = nil) {
        self.maxBytes = max(0, maxBytes)
        if let maxCount {
            self.maxCount = max(0, maxCount)
        }
        evictIfNeeded()
    }

    func trim(toBytes targetBytes: Int) {
        let limit = max(0, targetBytes)
        while totalBytes > limit, let lru = tail {
            removeNode(lru)
        }
    }

    func removeAll() {
        var cursor = head
        while let node = cursor {
            cursor = node.next
            node.prev = nil
            node.next = nil
        }
        head = nil
        tail = nil
        nodes.removeAll(keepingCapacity: false)
        totalBytes = 0
    }

    private func evictIfNeeded() {
        while (totalBytes > maxBytes || nodes.count > maxCount), let lru = tail {
            removeNode(lru)
        }
    }

    private func insertAtHead(_ node: Node) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil {
            tail = node
        }
    }

    private func moveToHead(_ node: Node) {
        guard head !== node else { return }
        let prev = node.prev
        let next = node.next
        prev?.next = next
        next?.prev = prev
        if tail === node {
            tail = prev
        }
        insertAtHead(node)
    }

    private func removeNode(_ node: Node) {
        let prev = node.prev
        let next = node.next
        prev?.next = next
        next?.prev = prev
        if head === node { head = next }
        if tail === node { tail = prev }
        node.prev = nil
        node.next = nil
        nodes.removeValue(forKey: node.key)
        totalBytes = max(0, totalBytes - node.cost)
    }
}
