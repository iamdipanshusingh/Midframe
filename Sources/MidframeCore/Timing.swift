/// Smoothed rate of events, e.g. new game frames per second.
public struct RateEstimator: Sendable {
    /// Weight of each new interval in the running average.
    public var smoothing: Double
    /// A gap longer than this (a pause, a static menu) forgets the history.
    public var resetGap: Double
    public private(set) var interval: Double?
    private var last: Double?

    public init(smoothing: Double = 0.15, resetGap: Double = 0.5) {
        self.smoothing = smoothing
        self.resetGap = resetGap
    }

    public mutating func record(time: Double) {
        defer { last = time }
        guard let last else { return }
        let gap = time - last
        guard gap > 0 else { return }
        if gap >= resetGap {
            interval = nil
        } else if let current = interval {
            interval = current + (gap - current) * smoothing
        } else {
            interval = gap
        }
    }

    public var fps: Double? { interval.map { 1 / $0 } }

    public mutating func reset() {
        interval = nil
        last = nil
    }
}

/// Decides when frame generation should run: only while the game's own frame rate is near 30 fps, with hysteresis so
/// it doesn't flap on the edges. Above that the game is already smooth; below it a single in-between frame isn't enough.
public struct FrameGenPolicy: Sendable {
    public var enterRange: ClosedRange<Double>
    public var stayRange: ClosedRange<Double>
    public private(set) var isActive = false

    public init(enterRange: ClosedRange<Double> = 22...40, stayRange: ClosedRange<Double> = 19...46) {
        self.enterRange = enterRange
        self.stayRange = stayRange
    }

    @discardableResult
    public mutating func update(gameFPS: Double?) -> Bool {
        guard let fps = gameFPS else {
            isActive = false
            return false
        }
        isActive = isActive ? stayRange.contains(fps) : enterRange.contains(fps)
        return isActive
    }

    public mutating func reset() { isActive = false }
}

/// When to show a real frame and the generated frame before it.
public struct PresentationPlan: Sendable, Equatable {
    /// Host time (seconds) to show the in-between frame.
    public let generatedTarget: Double
    /// Host time (seconds) to show the new real frame.
    public let realTarget: Double
}

/// The fixed delay every real frame is shown after it arrives while frame generation runs.
///
/// Interpolation needs the *next* real frame before it can make the in-between one, so the real frame has to wait half
/// a game-frame interval (16.7 ms at 30 fps) plus the time generation takes. A constant delay keeps the output evenly
/// paced even when generation time jitters. The delay rises at once when frames would be late and falls back slowly.
public struct LatencyBudget: Sendable {
    public private(set) var delay: Double
    /// Room for the buffer copy, queue hops and the GPU draw.
    public var margin: Double
    /// How much the delay may fall per update.
    public var lowerStep: Double

    public init(initialDelay: Double = 0.030, margin: Double = 0.003, lowerStep: Double = 0.0005) {
        self.delay = initialDelay
        self.margin = margin
        self.lowerStep = lowerStep
    }

    public static func required(uniqueInterval: Double, processingP95: Double, margin: Double) -> Double {
        uniqueInterval / 2 + processingP95 + margin
    }

    public mutating func update(uniqueInterval: Double, processingP95: Double) {
        let needed = Self.required(uniqueInterval: uniqueInterval, processingP95: processingP95, margin: margin)
        if needed > delay {
            delay = needed
        } else {
            delay = max(needed, delay - lowerStep)
        }
    }

    /// The real frame goes `delay` after it arrived; the generated frame goes halfway between the previous real frame
    /// and this one, so the output is evenly spaced.
    public func plan(arrival: Double, previousArrival: Double) -> PresentationPlan {
        let interval = max(0, arrival - previousArrival)
        return PresentationPlan(generatedTarget: arrival + delay - interval / 2, realTarget: arrival + delay)
    }
}
