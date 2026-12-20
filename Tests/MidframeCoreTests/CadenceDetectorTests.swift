import Testing
@testable import MidframeCore

/// Deterministic pseudo-random numbers so the tests never flake.
struct SeededRandom {
    var state: UInt64
    mutating func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(1 << 53)
    }
    mutating func uniform(_ range: ClosedRange<Double>) -> Double {
        range.lowerBound + (range.upperBound - range.lowerBound) * next()
    }
}

/// Runs a detector over a pattern and reports how many decisions after the warm-up were wrong.
func mistakes(pattern: [Bool], frames: Int, newScore: ClosedRange<Double>, repeatScore: ClosedRange<Double>,
              warmup: Int = 12) -> Int {
    var detector = CadenceDetector()
    var random = SeededRandom(state: 42)
    var wrong = 0
    for i in 0..<frames {
        let isNew = pattern[i % pattern.count]
        let score = random.uniform(isNew ? newScore : repeatScore)
        let decision = detector.classify(score: score)
        if i >= warmup && decision.isNewFrame != isNew { wrong += 1 }
    }
    return wrong
}

@Test func thirtyFPSGameInSixtyHzSignal() {
    #expect(mistakes(pattern: [true, false], frames: 600, newScore: 2...12, repeatScore: 0...0.1) == 0)
}

@Test func noisyCheapCardStillLearnsTheRhythm() {
    // Repeats carry visible noise; a fixed threshold of ~0.6 would call many of them new frames.
    #expect(mistakes(pattern: [true, false], frames: 600, newScore: 3...15, repeatScore: 0.3...0.7) == 0)
}

@Test func veryNoisyCardIsRecognisedByItsRhythm() {
    // Repeats as noisy as calm motion: only the alternation tells them apart.
    #expect(mistakes(pattern: [true, false], frames: 600, newScore: 6...20, repeatScore: 1.4...2.2, warmup: 40) == 0)
}

@Test func noisyRepeatsWithLittleMotionAreFoundByRhythm() {
    // Repeats too noisy for the clean path (above 1.2), new frames only ~4x above them: the rhythm decides.
    #expect(mistakes(pattern: [true, false], frames: 600, newScore: 4.5...8, repeatScore: 1.6...1.8, warmup: 40) == 0)
}

@Test func sixtyFPSGameWithVaryingMotionIsNotMistakenForRepeats() {
    #expect(mistakes(pattern: [true], frames: 600, newScore: 1.3...12, repeatScore: 0...0) == 0)
}

@Test func calmSceneAfterBusySceneIsStillDetected() {
    var detector = CadenceDetector()
    for i in 0..<40 { _ = detector.classify(score: i.isMultiple(of: 2) ? 20 : 0.05) }
    // A new frame with far less motion than the busy ones before it.
    #expect(detector.classify(score: 1.5).isNewFrame)
    #expect(!detector.classify(score: 0.08).isNewFrame)
}

@Test func fortyFPSGame() {
    #expect(mistakes(pattern: [true, true, false], frames: 600, newScore: 2...10, repeatScore: 0...0.1) == 0)
}

@Test func sixtyFPSGameIsAllNewFrames() {
    #expect(mistakes(pattern: [true], frames: 300, newScore: 0.6...8, repeatScore: 0...0) == 0)
}

@Test func staticScreenIsAllRepeats() {
    #expect(mistakes(pattern: [false], frames: 300, newScore: 0...0, repeatScore: 0...0.15) == 0)
}

@Test func signatureDifferenceIgnoresFaintNoise() {
    let a = [UInt8](repeating: 100, count: 1000)
    let noisy = a.enumerated().map { UInt8(Int($0.element) + ($0.offset % 3) - 1) } // ±1
    #expect(LumaSignature.difference(a, noisy) == 0)
    let moved = a.enumerated().map { $0.offset < 100 ? UInt8(200) : $0.element } // 10% of samples changed by 100
    #expect(abs(LumaSignature.difference(a, moved) - 9.7) < 0.001)
}
