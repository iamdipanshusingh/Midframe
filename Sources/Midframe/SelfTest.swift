import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal
import MidframeCore
import QuartzCore
import UniformTypeIdentifiers

/// `Midframe --self-test`: runs the test pattern through the real pipeline (cadence detection, VideoToolbox frame
/// generation, scheduling) against a simulated display, then reports what reached the "screen" and saves a real,
/// generated, real sequence as PNGs rendered through the real Metal + MetalFX path. Needs no window or permissions.
///
/// Options: --seconds N (default 6) · --noise N (default 2) · --quality sharp|fast · --game-fps N (default 30)
///          --display-hz N (default 180) · --out DIR (default ./selftest-output)
enum SelfTest {
    struct Report: Codable {
        var quality: String
        var gameFPSConfigured: Int
        var noise: Int
        var mode: String
        var cadenceAccuracy: Double
        var detectedGameFPS: Double
        var outputFPS: Double
        var generatedPerSecond: Double
        var evenlyPacedShare: Double
        var pacingJitterMs: Double
        var generationMsP50: Double
        var generationMsP95: Double
        var addedDelayMs: Double
        var realFrameLatencyMsMean: Double
        var realFrameLatencyMsMax: Double
        var processingSize: String
        var generationFailures: Int
        var lastGenerationError: String?
        var images: [String]
        var passed: Bool
        var failures: [String]
    }

    /// A frame that reached the simulated screen (no pixel buffer kept, so pools are never starved).
    private struct Shown {
        let time: Double
        let arrival: Double
        let kind: ScheduledFrame.Kind
    }

    static func run(arguments: [String]) -> Int32 {
        func option(_ name: String) -> String? {
            arguments.firstIndex(of: name).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        }
        let seconds = option("--seconds").flatMap(Double.init) ?? 6
        let noise = option("--noise").flatMap(Int.init) ?? 2
        let quality = option("--quality").flatMap(GenerationQuality.init(rawValue:)) ?? .sharp
        let gameFPS = option("--game-fps").flatMap(Int.init) ?? 30
        let displayHz = option("--display-hz").flatMap(Double.init) ?? 180
        let outDir = URL(fileURLWithPath: option("--out") ?? "selftest-output", isDirectory: true)
        let warmup = 2.0
        let start = CACurrentMediaTime()

        let stats = PipelineStats()
        let frameQueue = FrameQueue()
        let pipeline = Pipeline(frameQueue: frameQueue, stats: stats)
        pipeline.setQuality(quality)
        pipeline.setFrameGeneration(true)

        // The simulated screen: on every refresh, take the frame that's due, as the display thread does.
        let lock = NSLock()
        var shown: [Shown] = []
        var lastThree: [ScheduledFrame] = []
        var sample: [ScheduledFrame] = [] // one real → generated → real sequence, for the PNGs
        let displayQueue = DispatchQueue(label: "midframe.selftest.display", qos: .userInteractive)
        let display = DispatchSource.makeTimerSource(flags: .strict, queue: displayQueue)
        display.schedule(deadline: .now(), repeating: 1 / displayHz, leeway: .nanoseconds(0))
        display.setEventHandler {
            let now = CACurrentMediaTime()
            if let frame = frameQueue.takeDue(displayTime: now, refresh: 1 / displayHz, now: now) {
                lock.lock()
                shown.append(Shown(time: now, arrival: frame.arrival, kind: frame.kind))
                lastThree = Array((lastThree + [frame]).suffix(3))
                if sample.isEmpty, now > start + warmup + 1, lastThree.map(\.kind) == [.real, .generated, .real] {
                    sample = lastThree
                }
                lock.unlock()
            }
        }

        let source = TestPatternSource(gameFPS: gameFPS, noise: noise, deliverQueue: pipeline.queue)
        display.resume()
        do {
            try source.start { buffer, arrival, truth in pipeline.ingest(buffer, arrival: arrival, truth: truth) }
        } catch {
            print("Self-test couldn't start: \(error)")
            return 2
        }
        Thread.sleep(forTimeInterval: warmup)
        _ = stats.snapshot(queueCounters: frameQueue.takeCounters()) // measure only after the model has loaded
        Thread.sleep(forTimeInterval: max(1, seconds - warmup))
        source.stop()
        display.cancel()
        let snapshot = stats.snapshot(queueCounters: frameQueue.takeCounters())

        lock.lock()
        let measured = shown.filter { $0.time >= start + warmup }
        let sampleFrames = sample
        lock.unlock()
        let span = max((measured.last?.time ?? 0) - (measured.first?.time ?? 0), 0.001)
        var intervals = RollingWindow(capacity: max(1, measured.count))
        var even = 0
        for (a, b) in zip(measured, measured.dropFirst()) {
            let gap = b.time - a.time
            intervals.append(gap * 1000)
            if abs(gap - 1.0 / 60) < 0.002 { even += 1 }
        }
        let realLatencies = measured.filter { $0.kind != .generated }.map { ($0.time - $0.arrival) * 1000 }
        let generated = measured.filter { $0.kind == .generated }.count

        // Save a real → generated → real sequence, drawn through the real renderer at 1440p.
        var images: [String] = []
        if sampleFrames.count == 3, let renderer = try? Renderer() {
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            renderer.upscalingEnabled = true
            for (frame, name) in zip(sampleFrames, ["1-real", "2-generated", "3-real"]) {
                let url = outDir.appendingPathComponent("\(name).png")
                if let image = renderer.image(of: frame.buffer, size: PixelSize(width: 2560, height: 1440)),
                   writePNG(image, to: url) {
                    images.append(url.path)
                }
            }
        }

        var report = Report(
            quality: quality.rawValue, gameFPSConfigured: gameFPS, noise: noise, mode: snapshot.mode,
            cadenceAccuracy: snapshot.cadenceAccuracy ?? 0, detectedGameFPS: snapshot.gameFPS,
            outputFPS: Double(max(measured.count - 1, 0)) / span, generatedPerSecond: Double(generated) / span,
            evenlyPacedShare: Double(even) / Double(max(measured.count - 1, 1)),
            pacingJitterMs: intervals.standardDeviation ?? 0,
            generationMsP50: snapshot.generationMsP50, generationMsP95: snapshot.generationMsP95,
            addedDelayMs: snapshot.addedDelayMs,
            realFrameLatencyMsMean: realLatencies.isEmpty ? 0 : realLatencies.reduce(0, +) / Double(realLatencies.count),
            realFrameLatencyMsMax: realLatencies.max() ?? 0,
            processingSize: snapshot.processingSize, generationFailures: snapshot.generationFailures,
            lastGenerationError: snapshot.lastGenerationError, images: images, passed: true, failures: [])

        // What "working" means.
        var failures: [String] = []
        if report.cadenceAccuracy < 0.98 { failures.append("cadence accuracy below 98%") }
        if abs(report.outputFPS - 60) > 2 { failures.append("output not ~60 fps") }
        if gameFPS == 30 {
            if report.generatedPerSecond < 27 { failures.append("fewer than 27 generated frames per second") }
            if report.evenlyPacedShare < 0.95 { failures.append("fewer than 95% of frames evenly paced") }
            if report.realFrameLatencyMsMean > 45 { failures.append("real frames more than 45 ms late on average") }
        } else if report.generatedPerSecond > 1 {
            failures.append("generated frames for a game that doesn't need them")
        }
        report.failures = failures
        report.passed = failures.isEmpty

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(report) { print(String(decoding: data, as: UTF8.self)) }
        return report.passed ? 0 : 1
    }

    private static func writePNG(_ image: CGImage, to url: URL) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }
}

extension Renderer {
    /// Renders one frame off screen through the same path as the display, for checking output.
    func image(of frame: CVPixelBuffer, size: PixelSize) -> CGImage? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.pixelFormat, width: size.width,
                                                                  height: size.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor),
              let commandBuffer = commandQueue.makeCommandBuffer() else { return nil }
        var keepAlive: [AnyObject] = []
        encode(frame: frame, into: texture, commandBuffer: commandBuffer, keepAlive: &keepAlive)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        let rowBytes = size.width * 4
        var data = Data(count: rowBytes * size.height)
        data.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: rowBytes,
                             from: MTLRegionMake2D(0, 0, size.width, size.height), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: size.width, height: size.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                                                | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
