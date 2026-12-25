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
///          --record N: also save N seconds of what reached the screen as DIR/preview.html (a player) + DIR/frames/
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
        let recordSeconds = option("--record").flatMap(Double.init) ?? 0
        let recordStart = start + warmup + 1
        let recorder = recordSeconds > 0 ? try? Renderer() : nil
        let encodeQueue = DispatchQueue(label: "midframe.selftest.record", qos: .utility)
        var recorded: [Recorded] = []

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
                if let recorder, now >= recordStart, now < recordStart + recordSeconds,
                   let image = recorder.image(of: frame, size: PixelSize(width: 800, height: 450)) {
                    encodeQueue.async {
                        guard let jpeg = jpegData(image) else { return }
                        lock.lock()
                        recorded.append(Recorded(time: now - recordStart, generated: frame.kind == .generated, jpeg: jpeg))
                        lock.unlock()
                    }
                }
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
        displayQueue.sync {}
        encodeQueue.sync {}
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
                if let image = renderer.image(of: frame, size: PixelSize(width: 2560, height: 1440)),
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

        if recordSeconds > 0 {
            lock.lock()
            let frames = recorded.sorted { $0.time < $1.time }
            lock.unlock()
            let url = outDir.appendingPathComponent("preview.html")
            let frameDir = outDir.appendingPathComponent("frames", isDirectory: true)
            try? FileManager.default.removeItem(at: frameDir)
            try? FileManager.default.createDirectory(at: frameDir, withIntermediateDirectories: true)
            for (index, frame) in frames.enumerated() {
                try? frame.jpeg.write(to: frameDir.appendingPathComponent(String(format: "%03d.jpg", index)))
            }
            if (try? previewHTML(frames: frames, report: report).write(to: url, atomically: true, encoding: .utf8)) != nil {
                report.images.append(url.path)
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(report) { print(String(decoding: data, as: UTF8.self)) }
        return report.passed ? 0 : 1
    }

    private struct Recorded {
        let time: Double
        let generated: Bool
        let jpeg: Data
    }

    private static func jpegData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// A page that plays the recorded frames (saved next to it in frames/) at their real timing, with frame generation
    /// switchable off (real frames only, i.e. what the game sends) for comparison.
    private static func previewHTML(frames: [Recorded], report: Report) -> String {
        let list = frames.enumerated().map { index, frame in
            "{t:\(String(format: "%.4f", frame.time)),g:\(frame.generated),s:\"frames/\(String(format: "%03d", index)).jpg\"}"
        }.joined(separator: ",\n")
        let summary = String(format: "%.0f fps out · %.0f generated/s · generation %.1f / %.1f ms (p50 / p95) · "
                             + "real frames on screen %.0f ms after arrival · %.0f%% evenly paced",
                             report.outputFPS, report.generatedPerSecond, report.generationMsP50,
                             report.generationMsP95, report.realFrameLatencyMsMean, report.evenlyPacedShare * 100)
        return #"""
        <!DOCTYPE html>
        <html lang="en"><head><meta charset="utf-8"><title>Midframe preview</title>
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
          :root { color-scheme: dark; font-family: -apple-system, system-ui, sans-serif; }
          body { margin: 0; padding: 20px; background: #111; color: #ddd; }
          h1 { font-size: 18px; margin: 0 0 4px; color: #fff; }
          p { margin: 0 0 12px; font-size: 13px; line-height: 1.45; color: #aaa; max-width: 800px; }
          .stage { position: relative; max-width: 800px; aspect-ratio: 16 / 9; background: #000; border-radius: 8px; overflow: hidden; }
          canvas { width: 100%; height: 100%; display: block; }
          #badge { position: absolute; top: 10px; right: 10px; padding: 3px 8px; border-radius: 6px; font-size: 12px;
                   font-weight: 600; background: #e5484d; color: #fff; visibility: hidden; }
          .controls { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; margin: 12px 0; }
          button { font: inherit; font-size: 13px; padding: 6px 12px; border-radius: 6px; border: 1px solid #444;
                   background: #222; color: #eee; cursor: pointer; }
          button[aria-pressed="true"] { background: #2b5cd8; border-color: #2b5cd8; color: #fff; }
          button:focus-visible, input:focus-visible { outline: 2px solid #8ab4ff; outline-offset: 2px; }
          label { font-size: 13px; display: flex; gap: 6px; align-items: center; }
          #stats { font-variant-numeric: tabular-nums; }
        </style></head>
        <body>
          <h1>Midframe — headless run on this Mac</h1>
          <p>The built-in test pattern (a 30 fps game in a 60 Hz signal) went through the real pipeline: cadence
             detection, Apple's VideoToolbox frame generation and the Metal renderer. These are the frames that reached
             the screen, played back at their real timing.</p>
          <div class="stage"><canvas id="screen" width="800" height="450" aria-label="Recorded Midframe output"></canvas>
            <span id="badge">Generated</span></div>
          <div class="controls">
            <button id="gen" aria-pressed="true">Frame generation on · 60 fps</button>
            <button id="slow" aria-pressed="false">Slow motion ¼×</button>
            <label><input type="checkbox" id="mark"> Mark generated frames</label>
          </div>
          <p id="stats">\#(summary)</p>
          <p>Turn frame generation off to see the same recording as the game sends it (30 fps). In slow motion the
             ball, the spinning bar and the ticker each move in two steps per game frame when generation is on.</p>
        <script>
        const frames = [\#(list)];
        const images = frames.map(f => { const i = new Image(); i.src = f.s; return i; });
        const duration = frames.length ? frames[frames.length - 1].t + 1 / 60 : 1;
        const canvas = document.getElementById('screen'), ctx = canvas.getContext('2d');
        const badge = document.getElementById('badge'), genButton = document.getElementById('gen');
        const slowButton = document.getElementById('slow'), mark = document.getElementById('mark');
        let generation = true, speed = 1, clock = 0, last = null, shown = -1;
        genButton.onclick = () => {
          generation = !generation;
          genButton.setAttribute('aria-pressed', generation);
          genButton.textContent = generation ? 'Frame generation on · 60 fps' : 'Frame generation off · 30 fps';
        };
        slowButton.onclick = () => {
          speed = speed === 1 ? 0.25 : 1;
          slowButton.setAttribute('aria-pressed', speed !== 1);
        };
        function tick(now) {
          if (last !== null) clock = (clock + (now - last) / 1000 * speed) % duration;
          last = now;
          let index = -1;
          for (let i = 0; i < frames.length && frames[i].t <= clock; i++) if (generation || !frames[i].g) index = i;
          if (index < 0) index = frames.findIndex(f => !f.g);
          if (index !== shown && images[index] && images[index].complete && images[index].naturalWidth > 0) {
            ctx.drawImage(images[index], 0, 0, canvas.width, canvas.height);
            shown = index;
          }
          badge.style.visibility = mark.checked && frames[shown] && frames[shown].g ? 'visible' : 'hidden';
          requestAnimationFrame(tick);
        }
        requestAnimationFrame(tick);
        </script>
        </body></html>
        """#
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
    func image(of frame: ScheduledFrame, size: PixelSize) -> CGImage? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.pixelFormat, width: size.width,
                                                                  height: size.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor),
              let commandBuffer = commandQueue.makeCommandBuffer() else { return nil }
        var keepAlive: [AnyObject] = []
        encode(frame: frame.buffer, between: frame.between, into: texture, commandBuffer: commandBuffer,
               keepAlive: &keepAlive)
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
