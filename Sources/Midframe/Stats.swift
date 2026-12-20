import Foundation
import MidframeCore
import QuartzCore

/// What the stats overlay and the stats log show, measured over the last interval.
struct StatsSnapshot: Codable, Equatable {
    var source = ""
    var inputSize = ""
    var processingSize = ""
    var outputSize = ""
    var inputFPS = 0.0
    var gameFPS = 0.0
    /// Frames that actually reached the screen per second (from Metal's presented times).
    var outputFPS = 0.0
    /// Frames the display thread drew per second (presented or not: a hidden window draws but isn't presented).
    var drawnFPS = 0.0
    var windowVisible: Bool?
    /// The display link's refresh rate.
    var refreshHz = 0.0
    /// How long after the refresh it was drawn for each frame actually appeared (0 = on time), and its spread.
    var presentDelayMs = 0.0
    var presentDelaySpreadMs = 0.0
    /// Time between shown frames, rounded to whole milliseconds → count.
    var intervalHistogram: [String: Int] = [:]
    var generatedPerSecond = 0.0
    var mode = "Idle"
    var generationMsP50 = 0.0
    var generationMsP95 = 0.0
    /// The delay frame generation adds to real frames (half a game frame + generation time + margin).
    var addedDelayMs = 0.0
    /// From a frame reaching Midframe to it being on screen, averaged over real and passthrough frames.
    var latencyMs = 0.0
    /// Spread of the time between shown frames; 0 means perfectly even.
    var pacingJitterMs = 0.0
    var skipped = 0
    var late = 0
    /// Share of frames the cadence detector classified correctly (test pattern only, which knows the truth).
    var cadenceAccuracy: Double?
    var upscaler = ""
    /// Generation attempts that failed in the interval, and the latest reason.
    var generationFailures = 0
    var lastGenerationError: String?
}

/// Thread-safe accumulator fed by the processing queue and Metal's presented handlers.
final class PipelineStats: @unchecked Sendable {
    private let lock = NSLock()
    private var intervalStart = CACurrentMediaTime()

    private var inputFrames = 0
    private var presented = 0
    private var drawn = 0
    private var presentedGenerated = 0
    private var lastPresentedTime: Double?
    private var presentIntervals = RollingWindow(capacity: 240)
    private var latencies = RollingWindow(capacity: 240)
    private var presentDelays = RollingWindow(capacity: 240)
    private var histogram: [Int: Int] = [:]
    private var refreshIntervals = RollingWindow(capacity: 60)
    private var generationTimes = RollingWindow(capacity: 120)
    private var truthChecked = 0
    private var truthCorrect = 0
    private var generationFailures = 0
    private var lastGenerationError: String?

    private var state = StatsSnapshot()

    func update(_ change: (inout StatsSnapshot) -> Void) {
        lock.lock()
        change(&state)
        lock.unlock()
    }

    func recordInput(isNew: Bool, truth: Bool?) {
        lock.lock()
        inputFrames += 1
        if let truth {
            truthChecked += 1
            if truth == isNew { truthCorrect += 1 }
        }
        lock.unlock()
    }

    func recordGeneration(seconds: Double) {
        lock.lock()
        generationTimes.append(seconds * 1000)
        lock.unlock()
    }

    func recordGenerationFailure(_ reason: String) {
        lock.lock()
        generationFailures += 1
        lastGenerationError = reason
        lock.unlock()
    }

    func recordDrawn(refreshInterval: Double) {
        lock.lock()
        drawn += 1
        if refreshInterval > 0 { refreshIntervals.append(refreshInterval) }
        lock.unlock()
    }

    func recordPresent(presentedTime: Double, intendedTime: Double, arrival: Double, kind: ScheduledFrame.Kind) {
        guard presentedTime > 0 else { return }
        lock.lock()
        presented += 1
        presentDelays.append((presentedTime - intendedTime) * 1000)
        if kind == .generated {
            presentedGenerated += 1
        } else {
            latencies.append((presentedTime - arrival) * 1000)
        }
        if let last = lastPresentedTime {
            let gap = (presentedTime - last) * 1000
            if gap > 0 && gap < 200 {
                presentIntervals.append(gap)
                histogram[Int(gap.rounded()), default: 0] += 1
            }
        }
        lastPresentedTime = presentedTime
        lock.unlock()
    }

    /// The snapshot for the interval since the last call; interval counters restart.
    func snapshot(queueCounters: (skipped: Int, late: Int)) -> StatsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let now = CACurrentMediaTime()
        let seconds = max(now - intervalStart, 0.001)
        var s = state
        s.inputFPS = Double(inputFrames) / seconds
        s.outputFPS = Double(presented) / seconds
        s.drawnFPS = Double(drawn) / seconds
        s.refreshHz = refreshIntervals.mean.map { 1 / $0 } ?? 0
        s.presentDelayMs = presentDelays.mean ?? 0
        s.presentDelaySpreadMs = presentDelays.standardDeviation ?? 0
        s.intervalHistogram = Dictionary(uniqueKeysWithValues: histogram.map { ("\($0.key)", $0.value) })
        histogram.removeAll()
        s.generatedPerSecond = Double(presentedGenerated) / seconds
        s.generationMsP50 = generationTimes.percentile(0.5) ?? 0
        s.generationMsP95 = generationTimes.percentile(0.95) ?? 0
        s.latencyMs = latencies.mean ?? 0
        s.pacingJitterMs = presentIntervals.standardDeviation ?? 0
        s.skipped = queueCounters.skipped
        s.late = queueCounters.late
        s.cadenceAccuracy = truthChecked > 0 ? Double(truthCorrect) / Double(truthChecked) : nil
        s.generationFailures = generationFailures
        s.lastGenerationError = lastGenerationError
        generationFailures = 0
        inputFrames = 0
        presented = 0
        drawn = 0
        presentedGenerated = 0
        truthChecked = 0
        truthCorrect = 0
        intervalStart = now
        return s
    }

    func resetMeasurements() {
        lock.lock()
        presentIntervals.removeAll()
        latencies.removeAll()
        presentDelays.removeAll()
        generationTimes.removeAll()
        lastPresentedTime = nil
        lock.unlock()
    }
}

