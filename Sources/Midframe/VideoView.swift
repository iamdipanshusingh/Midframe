import AppKit
import MidframeCore
import QuartzCore

/// The view the video is drawn into: backed by a CAMetalLayer that the display thread renders to directly.
final class MetalVideoView: NSView {
    let metalLayer = CAMetalLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        metalLayer.pixelFormat = Renderer.pixelFormat
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.backgroundColor = NSColor.black.cgColor
        metalLayer.displaySyncEnabled = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func makeBackingLayer() -> CALayer { metalLayer }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? 1
        metalLayer.contentsScale = scale
        let size = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        if metalLayer.drawableSize != size { metalLayer.drawableSize = size }
    }
}

/// Runs the screen-refresh loop on its own high-priority thread, so UI work on the main thread can never delay a frame.
/// On every refresh it shows the newest frame that is due, then forgets about it.
final class DisplayDriver: NSObject {
    private let renderer: Renderer
    private let frameQueue: FrameQueue
    private let stats: PipelineStats
    private weak var layer: CAMetalLayer?
    private var thread: Thread?
    private var link: CADisplayLink?
    private var lastDrawInfo: Renderer.DrawInfo?
    private let infoLock = NSLock()

    init(view: MetalVideoView, renderer: Renderer, frameQueue: FrameQueue, stats: PipelineStats) {
        self.renderer = renderer
        self.frameQueue = frameQueue
        self.stats = stats
        self.layer = view.metalLayer
        super.init()
        view.metalLayer.device = renderer.device

        let ready = DispatchSemaphore(value: 0)
        var runLoop: RunLoop?
        let thread = Thread {
            runLoop = RunLoop.current
            RunLoop.current.add(NSMachPort(), forMode: .default) // keeps the run loop alive
            ready.signal()
            while !Thread.current.isCancelled {
                _ = autoreleasepool { RunLoop.current.run(mode: .default, before: .distantFuture) }
            }
        }
        thread.name = "Midframe display"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        self.thread = thread

        // Follows the view to whichever screen it is on, at that screen's refresh rate (e.g. 180 Hz).
        let link = view.displayLink(target: self, selector: #selector(refresh(_:)))
        if let runLoop { link.add(to: runLoop, forMode: .default) }
        self.link = link
    }

    func invalidate() {
        link?.invalidate()
        link = nil
        thread?.cancel()
        thread = nil
    }

    var drawInfo: Renderer.DrawInfo? {
        infoLock.lock()
        defer { infoLock.unlock() }
        return lastDrawInfo
    }

    /// Least time from drawing to showing. Overridable with MIDFRAME_PRESENT_LEAD_MS for measurements.
    static let minimumLead: Double = {
        if let ms = ProcessInfo.processInfo.environment["MIDFRAME_PRESENT_LEAD_MS"].flatMap(Double.init) { return ms / 1000 }
        return 0.006
    }()

    @objc private func refresh(_ link: CADisplayLink) {
        // Draw for the coming refresh, or the one after when it is too close to make reliably (at 180 Hz the coming
        // one is only ~5 ms away, and a window's picture also passes through the system compositor). The time is
        // passed to Metal so the frame appears on exactly that refresh, never early.
        let refreshInterval = link.targetTimestamp - link.timestamp
        let now = CACurrentMediaTime()
        var showTime = link.targetTimestamp
        while showTime - now < Self.minimumLead { showTime += refreshInterval }
        guard let frame = frameQueue.takeDue(displayTime: showTime, refresh: refreshInterval, now: now),
              let layer, let drawable = layer.nextDrawable(),
              let commandBuffer = renderer.commandQueue.makeCommandBuffer() else { return }
        let trace = FrameTrace.shared
        trace?.log("draw", showTime, now, CACurrentMediaTime(), link.timestamp, frame.target, frame.arrival,
                   frame.kind == .generated ? 1 : frame.kind == .real ? 0 : 2)
        var keepAlive: [AnyObject] = []
        let info = renderer.encode(frame: frame.buffer, between: frame.between, into: drawable.texture,
                                   commandBuffer: commandBuffer, keepAlive: &keepAlive)
        let stats = self.stats
        let intended = showTime
        drawable.addPresentedHandler { presented in
            stats.recordPresent(presentedTime: presented.presentedTime, intendedTime: intended,
                                arrival: frame.arrival, kind: frame.kind)
            trace?.log("present", intended, presented.presentedTime)
        }
        commandBuffer.present(drawable, atTime: showTime)
        commandBuffer.addCompletedHandler { buffer in
            withExtendedLifetime(keepAlive) {}
            trace?.log("gpu", intended, buffer.gpuStartTime, buffer.gpuEndTime, CACurrentMediaTime())
        }
        commandBuffer.commit()
        trace?.log("commit", showTime, CACurrentMediaTime())
        stats.recordDrawn(refreshInterval: refreshInterval)
        if let info {
            infoLock.lock()
            lastDrawInfo = info
            infoLock.unlock()
        }
    }
}
