import Foundation

/// A small least-recently-used cache whose entries also expire a fixed time after they were last used.
public struct ExpiringCache<Key: Hashable, Value> {
    private struct Entry {
        var value: Value
        var cost: Int
        var used: Date
    }

    public let countLimit: Int
    public let costLimit: Int
    public let lifetime: TimeInterval
    private let cost: (Value) -> Int
    private var entries: [Key: Entry] = [:]
    public private(set) var totalCost = 0

    public init(countLimit: Int, costLimit: Int = .max, lifetime: TimeInterval, cost: @escaping (Value) -> Int = { _ in 1 }) {
        self.countLimit = countLimit
        self.costLimit = costLimit
        self.lifetime = lifetime
        self.cost = cost
    }

    public var count: Int { entries.count }

    /// The value if it hasn't expired; a hit counts as a use.
    public mutating func value(for key: Key, now: Date) -> Value? {
        guard var entry = entries[key] else { return nil }
        guard now.timeIntervalSince(entry.used) < lifetime else {
            remove(key)
            return nil
        }
        entry.used = now
        entries[key] = entry
        return entry.value
    }

    public mutating func set(_ value: Value, for key: Key, now: Date) {
        remove(key)
        let size = cost(value)
        guard size <= costLimit else { return }
        entries[key] = Entry(value: value, cost: size, used: now)
        totalCost += size
        removeExpired(now: now)
        while entries.count > countLimit || totalCost > costLimit, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
            remove(oldest)
        }
    }

    public mutating func remove(_ key: Key) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        totalCost -= entry.cost
    }

    public mutating func removeExpired(now: Date) {
        for (key, entry) in entries where now.timeIntervalSince(entry.used) >= lifetime { remove(key) }
    }

    public mutating func removeAll() {
        entries = [:]
        totalCost = 0
    }
}

/// Recently used items kept for a short time under a key, so the same key can have its own item back.
public struct ReuseShelf<Key: Equatable, Item> {
    private var shelf: [(key: Key, item: Item, stored: Date)] = []
    public let limit: Int
    public let lifetime: TimeInterval

    public init(limit: Int, lifetime: TimeInterval) {
        self.limit = limit
        self.lifetime = lifetime
    }

    public var count: Int { shelf.count }

    /// Shelves an item and returns any it pushed out, oldest first, for the caller to recycle.
    public mutating func put(_ item: Item, for key: Key, now: Date) -> [Item] {
        var out = removeExpired(now: now)
        shelf.removeAll { $0.key == key }
        shelf.append((key, item, now))
        while shelf.count > limit { out.append(shelf.removeFirst().item) }
        return out
    }

    /// Takes the item shelved under this key, if it hasn't expired.
    public mutating func take(_ key: Key, now: Date) -> Item? {
        guard let index = shelf.firstIndex(where: { $0.key == key && now.timeIntervalSince($0.stored) < lifetime }) else { return nil }
        return shelf.remove(at: index).item
    }

    /// Takes the oldest item whatever its key, to recycle it.
    public mutating func takeOldest() -> Item? {
        shelf.isEmpty ? nil : shelf.removeFirst().item
    }

    /// Removes and returns expired items, oldest first.
    public mutating func removeExpired(now: Date) -> [Item] {
        let expired = shelf.filter { now.timeIntervalSince($0.stored) >= lifetime }.map(\.item)
        shelf.removeAll { now.timeIntervalSince($0.stored) >= lifetime }
        return expired
    }

    /// When the oldest item expires, so a caller can schedule one trim.
    public var nextExpiry: Date? { shelf.first.map { $0.stored.addingTimeInterval(lifetime) } }
}
