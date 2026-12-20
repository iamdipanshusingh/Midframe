/// A fixed-size window of the most recent values, with mean and percentile queries.
public struct RollingWindow: Sendable {
    public let capacity: Int
    private var storage: [Double] = []
    private var next = 0

    public init(capacity: Int) {
        precondition(capacity > 0, "capacity must be positive")
        self.capacity = capacity
        storage.reserveCapacity(capacity)
    }

    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }

    public mutating func append(_ value: Double) {
        if storage.count < capacity {
            storage.append(value)
        } else {
            storage[next] = value
        }
        next = (next + 1) % capacity
    }

    public mutating func removeAll() {
        storage.removeAll(keepingCapacity: true)
        next = 0
    }

    public var mean: Double? {
        storage.isEmpty ? nil : storage.reduce(0, +) / Double(storage.count)
    }

    public var maximum: Double? { storage.max() }

    /// The values from oldest to newest.
    public var ordered: [Double] {
        storage.count < capacity ? storage : Array(storage[next...] + storage[..<next])
    }

    /// Nearest-rank percentile; `fraction` is clamped to 0...1.
    public func percentile(_ fraction: Double) -> Double? {
        guard !storage.isEmpty else { return nil }
        let sorted = storage.sorted()
        let p = min(max(fraction, 0), 1)
        let rank = Int((p * Double(sorted.count - 1)).rounded())
        return sorted[rank]
    }

    /// Population standard deviation.
    public var standardDeviation: Double? {
        guard let mean else { return nil }
        let variance = storage.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(storage.count)
        return variance.squareRoot()
    }
}
