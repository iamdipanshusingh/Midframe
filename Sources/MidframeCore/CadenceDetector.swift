/// Luma "signatures": a coarse grid of 8-bit luma samples taken from a frame, cheap enough to compare every frame.
public enum LumaSignature {
    public static let gridWidth = 160
    public static let gridHeight = 90

    /// How different two signatures are: the mean per-sample luma difference after removing a small dead zone,
    /// so faint capture noise scores close to 0 while real motion scores clearly above it.
    public static func difference(_ a: [UInt8], _ b: [UInt8], deadZone: Int = 3) -> Double {
        precondition(a.count == b.count, "signatures must have the same size")
        guard !a.isEmpty else { return 0 }
        var total = 0
        a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                for i in 0..<pa.count {
                    let d = abs(Int(pa[i]) - Int(pb[i])) - deadZone
                    if d > 0 { total += d }
                }
            }
        }
        return Double(total) / Double(a.count)
    }
}

/// Tells new game frames from repeats in a capture card's fixed-rate signal.
///
/// A console running a game at 30 fps sends every frame twice in its 60 Hz HDMI signal. Through a capture card the two
/// copies are rarely bit-identical (compression and conversion add faint noise), so a fixed "identical?" test fails.
/// The detector scores each input frame against the last *new* frame and learns from recent scores where noise ends and
/// motion begins: repeats cluster near a noise floor, new frames sit well above it.
public struct CadenceDetector: Sendable {
    public struct Decision: Sendable, Equatable {
        public let isNewFrame: Bool
        public let score: Double
        public let threshold: Double
        /// True when the threshold came from a learned noise/motion split rather than the fallback.
        public let learned: Bool
    }

    /// Nothing at or below this score counts as a change, however clean the signal.
    public var floorThreshold: Double
    /// Used while there is no clear split between repeats and new frames (60 fps games, static screens).
    public var fallbackThreshold: Double
    /// Repeats are copies of the same picture, so their scores stay near the noise floor. A "low" cluster above this
    /// is calm motion in a 60 fps game, not repeats.
    public var maxNoiseLevel: Double
    /// Noisier repeats than `maxNoiseLevel` are still accepted up to this level, but only when they follow a game's
    /// rhythm: a repeat is never followed by another repeat (30–50 fps games), which calm 60 fps motion doesn't do.
    public var maxRhythmicNoiseLevel: Double
    private var recent: RollingWindow

    public init(window: Int = 32, floorThreshold: Double = 0.05, fallbackThreshold: Double = 0.25,
                maxNoiseLevel: Double = 1.2, maxRhythmicNoiseLevel: Double = 4) {
        self.floorThreshold = floorThreshold
        self.fallbackThreshold = fallbackThreshold
        self.maxNoiseLevel = maxNoiseLevel
        self.maxRhythmicNoiseLevel = maxRhythmicNoiseLevel
        self.recent = RollingWindow(capacity: window)
    }

    public mutating func classify(score: Double) -> Decision {
        let (threshold, learned) = currentThreshold()
        recent.append(score)
        return Decision(isNewFrame: score > threshold, score: score, threshold: threshold, learned: learned)
    }

    public func currentThreshold() -> (threshold: Double, learned: Bool) {
        guard recent.count >= 8,
              let low = recent.percentile(0.25),
              let high = recent.percentile(0.85) else {
            return (fallbackThreshold, false)
        }
        let noise = max(low, floorThreshold)
        // The geometric mean sits between the two clusters whatever the scale of the motion, so a calm new frame
        // after a busy one is still recognised.
        let split = max(floorThreshold, (noise * high).squareRoot())
        // Clean repeats: a wide gap is enough.
        if low <= maxNoiseLevel && high > noise * 4 && high - low > 0.2 { return (split, true) }
        // Noisy repeats: a narrower gap, but only with a game's rhythm, which calm 60 fps motion never has.
        if low <= maxRhythmicNoiseLevel && high > noise * 3 && followsGameRhythm(threshold: split) { return (split, true) }
        return (max(fallbackThreshold, floorThreshold), false)
    }

    /// True when, split at `threshold`, recent frames look like a game below 60 fps: between 15% and 55% repeats,
    /// and (allowing one slip) never two repeats in a row.
    private func followsGameRhythm(threshold: Double) -> Bool {
        let isRepeat = recent.ordered.map { $0 <= threshold }
        let repeats = isRepeat.filter { $0 }.count
        let share = Double(repeats) / Double(isRepeat.count)
        guard share >= 0.15 && share <= 0.55 else { return false }
        let doubles = zip(isRepeat, isRepeat.dropFirst()).filter { $0 && $1 }.count
        return doubles <= 1
    }

    public mutating func reset() {
        recent.removeAll()
    }
}
