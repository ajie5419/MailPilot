struct BoundedLRUCache<Key: Hashable, Value> {
    let capacity: Int
    private(set) var values: [Key: Value] = [:]
    private(set) var order: [Key] = []

    init(capacity: Int) { self.capacity = max(0, capacity) }

    subscript(_ key: Key) -> Value? { values[key] }

    mutating func get(_ key: Key) -> Value? {
        guard let value = values[key] else { return nil }
        if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
        order.append(key)
        return value
    }

    mutating func set(_ value: Value, forKey key: Key, promoteExisting: Bool = true) {
        if let idx = order.firstIndex(of: key) {
            if promoteExisting {
                order.remove(at: idx)
                order.append(key)
            }
        } else {
            order.append(key)
        }
        values[key] = value
        while order.count > capacity {
            let evicted = order.removeFirst()
            values.removeValue(forKey: evicted)
        }
    }

    mutating func remove(_ key: Key) {
        if values.removeValue(forKey: key) != nil {
            order.removeAll { $0 == key }
        }
    }

    mutating func removeAll() {
        values.removeAll()
        order.removeAll()
    }

    mutating func replace(values: [Key: Value], order: [Key]) {
        removeAll()
        for key in order {
            if let value = values[key] { set(value, forKey: key) }
        }
    }
}
