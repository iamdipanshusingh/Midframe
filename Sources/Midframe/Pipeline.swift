import CoreVideo
import Foundation
import MidframeCore
import QuartzCore

/// Samples a coarse grid of luma values from a frame, for the cadence detector. Each value is the average of a 4×4
/// patch, which cancels most per-pixel capture noise (4× less) while moving edges still change it clearly.
enum LumaSampler {
    static let patch = 4

    static func signature(of buffer: CVPixelBuffer) -> [UInt8]? {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let gw = LumaSignature.gridWidth, gh = LumaSignature.gridHeight
        var out = [UInt8](repeating: 0, count: gw * gh)

        // Where luma lives for each layout: plane base, bytes per row, bytes per pixel, offset of Y in a pixel.
        let base: UnsafeMutableRawPointer?, rowBytes: Int, step: Int, offset: Int
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)
            rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            step = 1; offset = 0
        case kCVPixelFormatType_422YpCbCr8_yuvs:
            base = CVPixelBufferGetBaseAddress(buffer); rowBytes = CVPixelBufferGetBytesPerRow(buffer); step = 2; offset = 0
        case kCVPixelFormatType_422YpCbCr8:
            base = CVPixelBufferGetBaseAddress(buffer); rowBytes = CVPixelBufferGetBytesPerRow(buffer); step = 2; offset = 1
        case kCVPixelFormatType_32BGRA:
            base = CVPixelBufferGetBaseAddress(buffer); rowBytes = CVPixelBufferGetBytesPerRow(buffer); step = 4; offset = 1 // green ≈ luma
        default:
            return nil
        }
        guard let base, width >= patch * gw, height >= patch * gh else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let half = patch / 2, count = patch * patch
        for gy in 0..<gh {
            let y0 = (gy * 2 + 1) * height / (gh * 2) - half
            for gx in 0..<gw {
                let x0 = (gx * 2 + 1) * width / (gw * 2) - half
                var sum = 0
                for dy in 0..<patch {
                    let row = bytes + (y0 + dy) * rowBytes + offset
                    for dx in 0..<patch { sum += Int(row[(x0 + dx) * step]) }
                }
                out[gy * gw + gx] = UInt8(sum / count)
            }
        }
        return out
    }
}

/// Turns the source's frames into a schedule of real and generated frames.
///
/// For each frame from the capture card: decide whether it's a new game frame or a repeat; while the game runs near
/// 30 fps, delay each new real frame by a small fixed budget and generate the frame halfway to the previous one, so the
/// screen gets an evenly spaced 60 fps. Otherwise, show frames as soon as they arrive.
final class Pipeline: @unchecked Sendable { // state is confined to `queue`
    let queue = DispatchQueue(label: "midframe.pipeline", qos: .userInteractive)
    let frameQueue: FrameQueue
    let stats: PipelineStats
    private let generator: FrameGenerator

    // Settings (pipeline queue).
    private var frameGenerationEnabled = true
    private var quality: GenerationQuality = .sharp

    // State (pipeline queue).
    private var inputSize: PixelSize?
    private var cadence = CadenceDetector()
    private var lastSignature: [UInt8]?
    private var lastNewArrival: Double?
    private var gameRate = RateEstimator()
    private var policy = FrameGenPolicy()
    /// Falls by at most ~3 ms a second: every change of the delay moves frames against the screen's refreshes.
    private var budget = LatencyBudget(lowerStep: 0.0001)
    /// Recent generation times, for the delay budget: about the last 10 s.
    private var generationTimes = RollingWindow(capacity: 300)
    /// The first generations of a new session are slow while the GPU warms up; they don't count.
    private var measuredEpoch = -1
    private var warmupLeft = 0
    private var previous: (buffer: CVPixelBuffer, time: Double)?
    private var generationInFlight = false

    init(frameQueue: FrameQueue, stats: PipelineStats) {
        self.frameQueue = frameQueue
        self.stats = stats
        self.generator = FrameGenerator(ownerQueue: queue)
    }

    func setFrameGeneration(_ enabled: Bool) {
        queue.async {
            self.frameGenerationEnabled = enabled
            self.applyGeneratorSettings()
        }
    }

    func setQuality(_ quality: GenerationQuality) {
        queue.async {
            self.quality = quality
            self.applyGeneratorSettings()
        }
    }

    /// Forgets everything about the previous source.
    func reset() {
        queue.async {
            self.inputSize = nil
            self.resetCadence()
            self.generator.configure(input: nil, quality: self.quality, enabled: false)
            self.frameQueue.reset()
            self.stats.resetMeasurements()
            self.publishState()
        }
    }

    private func resetCadence() {
        cadence.reset()
        lastSignature = nil
        lastNewArrival = nil
        gameRate.reset()
        policy.reset()
        previous = nil
    }

    private func applyGeneratorSettings() {
        generator.configure(input: inputSize, quality: quality, enabled: frameGenerationEnabled)
        if !frameGenerationEnabled { policy.reset() }
        previous = nil
        publishState()
    }

    /// Takes one frame from the source. Call on `queue`. `truth` is set only by the test pattern, which knows which
    /// frames are new, so the cadence detector's accuracy can be measured.
    func ingest(_ buffer: CVPixelBuffer, arrival: Double, truth: Bool? = nil) {
        dispatchPrecondition(condition: .onQueue(queue))
        let size = PixelSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        if size != inputSize {
            inputSize = size
            resetCadence()
            applyGeneratorSettings()
        }

        // 1. New game frame or a repeat?
        let signature = LumaSampler.signature(of: buffer)
        let isNew: Bool
        if let signature, let last = lastSignature {
            let changed = cadence.classify(score: LumaSignature.difference(signature, last)).isNewFrame
            isNew = changed || policy.isFrameDue(sinceLastNew: arrival - (lastNewArrival ?? arrival))
        } else {
            isNew = true
        }
        stats.recordInput(isNew: isNew, truth: truth)

        guard isNew else {
            // A repeat. While generating, the generated frame takes its slot; otherwise show it (it costs nothing and
            // protects 60 fps games from a detector mistake).
            if !policy.isActive {
                frameQueue.push(ScheduledFrame(buffer: buffer, target: arrival, arrival: arrival, kind: .passthrough))
            }
            return
        }
        lastSignature = signature
        let previousArrival = lastNewArrival
        lastNewArrival = arrival
        gameRate.record(time: arrival)

        // 2. Generate, or pass straight through?
        let canGenerate = frameGenerationEnabled && generator.isReady
        let wanted = policy.update(gameFPS: gameRate.fps, time: arrival) // keeps counting while the model loads
        let active = canGenerate && wanted
        let prepared = canGenerate ? generator.prepare(buffer) : nil

        if active, let prepared {
            let expected = quality == .fast ? 0.006 : 0.013
            // The generated frame must be ready, and queued, before the display picks it up.
            let ready = (generationTimes.percentile(0.99) ?? expected) + frameQueue.displayLead
            budget.update(uniqueInterval: LatencyBudget.gameInterval, processing: ready)
            let plan = budget.plan(arrival: arrival,
                                   previousArrival: previousArrival ?? arrival - LatencyBudget.gameInterval)
            frameQueue.push(ScheduledFrame(buffer: buffer, target: plan.realTarget, arrival: arrival, kind: .real))

            if let previous, !generationInFlight {
                generationInFlight = true
                let started = CACurrentMediaTime()
                generator.interpolate(previous: previous.buffer, previousTime: previous.time,
                                      current: prepared, currentTime: arrival) { [weak self] result in
                    guard let self else { return }
                    self.queue.async {
                        self.generationInFlight = false
                        switch result {
                        case .success(let generated):
                            let elapsed = CACurrentMediaTime() - started
                            FrameTrace.shared?.log("gen", started, started + elapsed, plan.generatedTarget)
                            self.stats.recordGeneration(seconds: elapsed)
                            if self.generator.sessionEpoch != self.measuredEpoch {
                                self.measuredEpoch = self.generator.sessionEpoch
                                self.generationTimes.removeAll()
                                self.warmupLeft = 8
                            }
                            if self.warmupLeft > 0 {
                                self.warmupLeft -= 1
                            } else {
                                self.generationTimes.append(elapsed)
                            }
                            self.frameQueue.push(ScheduledFrame(buffer: generated, target: plan.generatedTarget,
                                                                arrival: arrival, kind: .generated,
                                                                between: (previous.buffer, prepared)))
                        case .failure(let error):
                            self.stats.recordGenerationFailure(error.localizedDescription)
                        }
                    }
                }
            }
        } else {
            frameQueue.push(ScheduledFrame(buffer: buffer, target: arrival, arrival: arrival, kind: .passthrough))
        }
        previous = prepared.map { ($0, arrival) }
        publishState()
    }

    private func publishState() {
        let mode: String
        switch generator.state {
        case .off:
            mode = "Frame generation off"
        case .failed(let reason):
            mode = "Frame generation unavailable: \(reason)"
        case .loading:
            mode = "Loading frame generation…"
        case .ready:
            if policy.isActive {
                mode = String(format: "Generating: %.0f → %.0f fps", gameRate.fps ?? 30, 2 * (gameRate.fps ?? 30))
            } else if let fps = gameRate.fps {
                mode = String(format: "Standing by (game at %.0f fps)", fps)
            } else {
                mode = "Standing by"
            }
        }
        let processing = generator.processingSize.map { "\($0)" } ?? "–"
        let input = inputSize.map { "\($0)" } ?? "–"
        let fps = gameRate.fps ?? 0
        let delay = policy.isActive ? budget.delay * 1000 : 0
        stats.update {
            $0.mode = mode
            $0.processingSize = processing
            $0.inputSize = input
            $0.gameFPS = fps
            $0.addedDelayMs = delay
        }
    }
}
