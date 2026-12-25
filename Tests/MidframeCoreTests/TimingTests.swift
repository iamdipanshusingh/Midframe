import Testing
@testable import MidframeCore

@Test func rateEstimatorConvergesAndResetsAfterPause() {
    var rate = RateEstimator()
    for i in 0..<60 { rate.record(time: Double(i) / 30) }
    #expect(abs((rate.fps ?? 0) - 30) < 0.01)
    rate.record(time: 10) // a long pause
    #expect(rate.fps == nil)
}

@Test func policyRunsNearThirtyWithHysteresis() {
    var policy = FrameGenPolicy()
    var time = 0.0
    // Feeds one rate for a while, at 30 updates a second, and returns whether generation is on at the end.
    func hold(_ fps: Double?, for seconds: Double) -> Bool {
        var active = policy.isActive
        let end = time + seconds
        while time < end {
            active = policy.update(gameFPS: fps, time: time)
            time += 1.0 / 30
        }
        return active
    }
    #expect(!hold(nil, for: 1))
    #expect(!hold(60, for: 2))
    #expect(!hold(30, for: 0.5)) // needs a steady second first
    #expect(hold(30, for: 1))
    #expect(hold(44, for: 2)) // inside the stay range, so it doesn't flap off
    #expect(hold(60, for: 0.3)) // a short burst doesn't turn it off
    #expect(!hold(60, for: 1))
    #expect(!hold(44, for: 2)) // and doesn't come back until it is near 30 again
    #expect(hold(38, for: 1.1))
}

@Test func menuWhoseRateJumpsAroundNeverTurnsGenerationOn() {
    var policy = FrameGenPolicy()
    var time = 0.0
    for step in 0..<300 {
        let fps: Double? = [30, 55, nil, 25, 60, 33][step / 8 % 6] // a new rate every ~0.27 s
        let active = policy.update(gameFPS: fps, time: time)
        #expect(!active)
        time += 1.0 / 30
    }
}

@Test func latencyBudgetMatchesHalfIntervalPlusProcessing() {
    var budget = LatencyBudget(initialDelay: 0, margin: 0.003)
    budget.update(uniqueInterval: 1.0 / 30, processingP95: 0.004)
    #expect(abs(budget.delay - (1.0 / 60 + 0.004 + 0.003)) < 1e-9)
}

@Test func latencyBudgetRisesAtOnceAndFallsSlowly() {
    var budget = LatencyBudget(initialDelay: 0.020, margin: 0)
    budget.update(uniqueInterval: 1.0 / 30, processingP95: 0.012)
    let high = budget.delay
    #expect(abs(high - (1.0 / 60 + 0.012)) < 1e-9)
    budget.update(uniqueInterval: 1.0 / 30, processingP95: 0.002)
    #expect(abs(budget.delay - (high - budget.lowerStep)) < 1e-9)
}

@Test func planSpacesFramesEvenly() {
    let budget = LatencyBudget(initialDelay: 0.025)
    let previous = budget.plan(arrival: 1.0, previousArrival: 1.0 - 1.0 / 30)
    let current = budget.plan(arrival: 1.0 + 1.0 / 30, previousArrival: 1.0)
    let a = current.generatedTarget - previous.realTarget
    let b = current.realTarget - current.generatedTarget
    #expect(abs(a - 1.0 / 60) < 1e-9)
    #expect(abs(b - 1.0 / 60) < 1e-9)
    #expect(abs(current.realTarget - (1.0 + 1.0 / 30) - 0.025) < 1e-9)
}

@Test func rollingWindowPercentiles() {
    var window = RollingWindow(capacity: 5)
    for v in [5.0, 1, 4, 2, 3, 100] { window.append(v) } // 5.0 drops out
    #expect(window.count == 5)
    #expect(window.percentile(0) == 1)
    #expect(window.percentile(0.5) == 3)
    #expect(window.percentile(1) == 100)
    #expect(window.mean == 22)
    #expect(window.ordered == [1, 4, 2, 3, 100])
}
