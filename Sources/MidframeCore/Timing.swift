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
    /// How long the game rate must point the other way before generation starts or stops. Menus and loading screens
    /// jump between still and 60 fps; without this they toggle it, and every toggle shifts the delay (a hitch).
    public var enterDelay: Double
    public var leaveDelay: Double
    public private(set) var isActive = false
    private var changingSince: Double?

    public init(enterRange: ClosedRange<Double> = 22...40, stayRange: ClosedRange<Double> = 19...46,
                enterDelay: Double = 1, leaveDelay: Double = 0.5) {
        self.enterRange = enterRange
        self.stayRange = stayRange
        self.enterDelay = enterDelay
        self.leaveDelay = leaveDelay
    }

    /// `gameFPS` nil (no steady rate, e.g. a still screen) counts as out of range.
    @discardableResult
    public mutating func update(gameFPS: Double?, time: Double) -> Bool {
        let wanted = gameFPS.map { isActive ? stayRange.contains($0) : enterRange.contains($0) } ?? false
        guard wanted != isActive else {
            changingSince = nil
            return isActive
        }
        let since = changingSince ?? time
        changingSince = since
        if time - since >= (isActive ? leaveDelay : enterDelay) {
            isActive = wanted
            changingSince = nil
        }
        return isActive
    }

    /// While generating, a 30 fps game's next frame is due every second frame of the 60 Hz signal, so it is taken as
    /// new even when nothing visibly moved. Otherwise calm scenes would lose frames, and still ones would switch
    /// generation off and back on. For a picture that really is still, this only repeats it.
    public func isFrameDue(sinceLastNew: Double) -> Bool {
        isActive && sinceLastNew > 0.025 // between one (16.7 ms) and two (33.3 ms) signal frames
    }

    public mutating func reset() {
        isActive = false
        changingSince = nil
    }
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
    /// The longest game-frame interval planned for (30 fps). Fixed, so a wobbling game rate never moves the delay.
    public static let gameInterval = 1.0 / 30
    /// A one-off stall must not turn into a long delay, which then takes seconds to come down.
    public static let longestDelay = 0.1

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

    public static func required(uniqueInterval: Double, processing: Double, margin: Double) -> Double {
        uniqueInterval / 2 + processing + margin
    }

    public mutating func update(uniqueInterval: Double, processing: Double) {
        let needed = min(Self.longestDelay,
                         Self.required(uniqueInterval: uniqueInterval, processing: processing, margin: margin))
        if needed > delay {
            delay = needed
        } else {
            delay = max(needed, delay - lowerStep)
        }
    }

    /// The real frame goes `delay` after it arrived; the generated frame goes halfway between the previous real frame
    /// and this one, so the output is evenly spaced. After a longer gap it goes where it would at 30 fps, since the
    /// delay leaves no time to show it earlier.
    public func plan(arrival: Double, previousArrival: Double) -> PresentationPlan {
        let interval = min(max(0, arrival - previousArrival), Self.gameInterval)
        return PresentationPlan(generatedTarget: arrival + delay - interval / 2, realTarget: arrival + delay)
    }
}
