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
    func step(_ fps: Double?) -> Bool { policy.update(gameFPS: fps) }
    #expect(!step(nil))
    #expect(!step(60))
    #expect(step(30))
    #expect(step(44)) // inside the stay range, so it doesn't flap off
    #expect(!step(50))
    #expect(!step(44)) // and doesn't come back until it is near 30 again
    #expect(step(38))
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
