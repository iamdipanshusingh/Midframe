import AppKit
import AVFoundation
import MidframeCore
import Observation

struct DeviceOption: Identifiable, Hashable {
    let id: String
    let name: String

    static let testPatternID = "midframe.test-pattern"
    static let autoAudioID = "midframe.audio.auto"
    static let noAudioID = "midframe.audio.none"
}

/// Everything the UI shows. Changed only on the main thread.
@MainActor @Observable
final class AppModel {
    var videoDevices: [DeviceOption] = []
    var audioDevices: [DeviceOption] = []
    var videoSelection = DeviceOption.testPatternID
    var audioSelection = DeviceOption.autoAudioID
    var frameGeneration = true
    var quality: GenerationQuality = .sharp
    var upscaling = true
    var showStats = true
    var volume = 1.0
    var isRunning = false
    var controlsVisible = true
    var statusMessage: String?
    var sourceDescription = ""
    var stats = StatsSnapshot()
}

/// Options for launching from the command line, mainly for testing: `--autostart --source test-pattern
/// --stats-log /tmp/midframe.jsonl --quit-after 10`.
struct LaunchOptions {
    var autostart = false
    var source: String?
    var statsLog: String?
    var quitAfter: Double?
    var fullScreen = false
    var quality: GenerationQuality?
    var noise = 0
    var gameFPS = 30
    var floating = false
    var windowSize: CGSize?

    init(arguments: [String]) {
        var i = 1
        func value() -> String? {
            guard i + 1 < arguments.count else { return nil }
            i += 1
            return arguments[i]
        }
        while i < arguments.count {
            switch arguments[i] {
            case "--autostart": autostart = true
            case "--source": source = value()
            case "--stats-log": statsLog = value()
            case "--quit-after": quitAfter = value().flatMap(Double.init)
            case "--fullscreen": fullScreen = true
            case "--quality": quality = value().flatMap(GenerationQuality.init(rawValue:))
            case "--noise": noise = value().flatMap(Int.init) ?? 0
            case "--game-fps": gameFPS = value().flatMap(Int.init) ?? 30
            case "--float": floating = true
            case "--window-size":
                let parts = (value() ?? "").split(separator: "x").compactMap { Double($0) }
                if parts.count == 2 { windowSize = CGSize(width: parts[0], height: parts[1]) }
            default: break
            }
            i += 1
        }
    }
}

/// Connects the model and UI to the pipeline, the renderer and the sources.
@MainActor
final class AppController {
    let model = AppModel()
    let options: LaunchOptions
    let stats = PipelineStats()
    let frameQueue = FrameQueue()
    let pipeline: Pipeline
    let renderer: Renderer?
    private var displayDriver: DisplayDriver?
    private var source: FrameSource?
    private var statsTimer: Timer?
    private var statsLog: FileHandle?
    private var hideTimer: Timer?
    private weak var window: NSWindow?
    private let defaults = UserDefaults.standard

    init(options: LaunchOptions) {
        self.options = options
        pipeline = Pipeline(frameQueue: frameQueue, stats: stats)
        do {
            renderer = try Renderer()
        } catch {
            renderer = nil
            model.statusMessage = "Metal isn't available: \(error.localizedDescription)"
        }
        loadSettings()
        if let quality = options.quality { model.quality = quality }
        pipeline.setFrameGeneration(model.frameGeneration)
        pipeline.setQuality(model.quality)
        renderer?.upscalingEnabled = model.upscaling
        if let path = options.statsLog {
            FileManager.default.createFile(atPath: path, contents: nil)
            statsLog = FileHandle(forWritingAtPath: path)
        }
        refreshDevices()
        if let wanted = options.source { selectSource(matching: wanted) }

        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshDevices() }
            }
        }
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.publishStats() }
        }
    }

    func attach(view: MetalVideoView, window: NSWindow) {
        self.window = window
        guard let renderer else { return }
        displayDriver = DisplayDriver(view: view, renderer: renderer, frameQueue: frameQueue, stats: stats)
    }

    // MARK: - Devices

    func refreshDevices() {
        model.videoDevices = [DeviceOption(id: DeviceOption.testPatternID, name: "Test pattern (no card needed)")]
            + CaptureDevices.video().map { DeviceOption(id: $0.uniqueID, name: $0.localizedName) }
        model.audioDevices = [DeviceOption(id: DeviceOption.autoAudioID, name: "Audio: the card's own"),
                              DeviceOption(id: DeviceOption.noAudioID, name: "Audio: off")]
            + CaptureDevices.audio().map { DeviceOption(id: $0.uniqueID, name: $0.localizedName) }
        if !model.videoDevices.contains(where: { $0.id == model.videoSelection }) {
            model.videoSelection = DeviceOption.testPatternID
        }
        if !model.audioDevices.contains(where: { $0.id == model.audioSelection }) {
            model.audioSelection = DeviceOption.autoAudioID
        }
    }

    private func selectSource(matching wanted: String) {
        if wanted == "test-pattern" {
            model.videoSelection = DeviceOption.testPatternID
        } else if let match = model.videoDevices.first(where: { $0.name.localizedCaseInsensitiveContains(wanted) }) {
            model.videoSelection = match.id
        }
    }

    private func audioDevice(for video: AVCaptureDevice) -> AVCaptureDevice? {
        let devices = CaptureDevices.audio()
        switch model.audioSelection {
        case DeviceOption.noAudioID:
            return nil
        case DeviceOption.autoAudioID:
            return DeviceMatcher.bestAudioMatch(videoName: video.localizedName,
                                                audioNames: devices.map(\.localizedName)).map { devices[$0] }
        default:
            return devices.first { $0.uniqueID == model.audioSelection }
        }
    }

    // MARK: - Running

    func toggleRunning() { model.isRunning ? stop() : start() }

    func start() {
        guard !model.isRunning, renderer != nil else { return }
        model.statusMessage = nil
        if model.videoSelection == DeviceOption.testPatternID {
            run(TestPatternSource(gameFPS: options.gameFPS, noise: options.noise, deliverQueue: pipeline.queue))
            return
        }
        guard let device = CaptureDevices.video().first(where: { $0.uniqueID == model.videoSelection }) else {
            model.statusMessage = "That capture device isn't connected."
            return
        }
        Task { @MainActor in
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                model.statusMessage = "Midframe needs Camera access to read the capture card: "
                    + "System Settings › Privacy & Security › Camera."
                return
            }
            var audio = audioDevice(for: device)
            if audio != nil, await !AVCaptureDevice.requestAccess(for: .audio) {
                audio = nil
                model.statusMessage = "No sound: Microphone access is off (System Settings › Privacy & Security)."
            }
            run(CaptureSource(device: device, audioDevice: audio, queue: pipeline.queue, maxHeight: screenPixelHeight()))
        }
    }

    private func run(_ source: FrameSource) {
        pipeline.reset()
        source.volume = Float(model.volume)
        self.source = source
        model.isRunning = true
        model.sourceDescription = ""
        let pipeline = self.pipeline
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try source.start { buffer, arrival, truth in pipeline.ingest(buffer, arrival: arrival, truth: truth) }
                DispatchQueue.main.async { self.model.sourceDescription = source.formatDescription }
            } catch {
                DispatchQueue.main.async {
                    self.model.isRunning = false
                    self.source = nil
                    self.model.statusMessage = error.localizedDescription
                }
            }
        }
        scheduleControlsHide()
    }

    func stop() {
        source?.stop()
        source = nil
        pipeline.reset()
        model.isRunning = false
        showControls()
    }

    /// The screen's height in pixels; capture formats taller than this aren't worth their bandwidth.
    private func screenPixelHeight() -> Int {
        guard let screen = window?.screen ?? NSScreen.main else { return 1440 }
        return Int(screen.frame.height * screen.backingScaleFactor)
    }

    // MARK: - Settings

    func selectVideo(_ id: String) {
        guard id != model.videoSelection else { return }
        let wasRunning = model.isRunning
        if wasRunning { stop() }
        model.videoSelection = id
        saveSettings()
        if wasRunning { start() }
    }

    func selectAudio(_ id: String) {
        guard id != model.audioSelection else { return }
        let wasRunning = model.isRunning && model.videoSelection != DeviceOption.testPatternID
        if wasRunning { stop() }
        model.audioSelection = id
        saveSettings()
        if wasRunning { start() }
    }

    func setFrameGeneration(_ on: Bool) {
        guard on != model.frameGeneration else { return }
        model.frameGeneration = on
        pipeline.setFrameGeneration(on)
        saveSettings()
    }

    func setQuality(_ quality: GenerationQuality) {
        guard quality != model.quality else { return }
        model.quality = quality
        pipeline.setQuality(quality)
        saveSettings()
    }

    func setUpscaling(_ on: Bool) {
        guard on != model.upscaling else { return }
        model.upscaling = on
        renderer?.upscalingEnabled = on
        saveSettings()
    }

    func setShowStats(_ on: Bool) {
        model.showStats = on
        saveSettings()
    }

    func setVolume(_ volume: Double) {
        model.volume = volume
        source?.volume = Float(volume)
        saveSettings()
    }

    private func loadSettings() {
        if let v = defaults.string(forKey: "videoSelection") { model.videoSelection = v }
        if let a = defaults.string(forKey: "audioSelection") { model.audioSelection = a }
        if defaults.object(forKey: "frameGeneration") != nil { model.frameGeneration = defaults.bool(forKey: "frameGeneration") }
        if let q = defaults.string(forKey: "quality").flatMap(GenerationQuality.init(rawValue:)) { model.quality = q }
        if defaults.object(forKey: "upscaling") != nil { model.upscaling = defaults.bool(forKey: "upscaling") }
        if defaults.object(forKey: "showStats") != nil { model.showStats = defaults.bool(forKey: "showStats") }
        if defaults.object(forKey: "volume") != nil { model.volume = defaults.double(forKey: "volume") }
    }

    private func saveSettings() {
        defaults.set(model.videoSelection, forKey: "videoSelection")
        defaults.set(model.audioSelection, forKey: "audioSelection")
        defaults.set(model.frameGeneration, forKey: "frameGeneration")
        defaults.set(model.quality.rawValue, forKey: "quality")
        defaults.set(model.upscaling, forKey: "upscaling")
        defaults.set(model.showStats, forKey: "showStats")
        defaults.set(model.volume, forKey: "volume")
    }

    // MARK: - Controls auto-hide

    /// Mouse moved: show the controls, then hide them again after a few idle seconds while playing.
    func userActivity() {
        showControls()
        scheduleControlsHide()
    }

    private func showControls() {
        hideTimer?.invalidate()
        if !model.controlsVisible { model.controlsVisible = true }
    }

    private func scheduleControlsHide() {
        hideTimer?.invalidate()
        guard model.isRunning else { return }
        hideTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.model.isRunning else { return }
                self.model.controlsVisible = false
                NSCursor.setHiddenUntilMouseMoves(true)
            }
        }
    }

    // MARK: - Stats

    private func publishStats() {
        var snapshot = stats.snapshot(queueCounters: frameQueue.takeCounters())
        snapshot.source = model.sourceDescription
        snapshot.windowVisible = window.map { $0.occlusionState.contains(.visible) }
        if let info = displayDriver?.drawInfo {
            snapshot.outputSize = "\(info.output)"
            snapshot.upscaler = info.upscaled ? "MetalFX \(info.source) → \(info.output)" : "off (\(info.source) drawn at \(info.output))"
        }
        model.stats = snapshot
        if let statsLog, model.isRunning, let line = try? JSONEncoder().encode(snapshot) {
            statsLog.write(line + Data("\n".utf8))
        }
    }
}
