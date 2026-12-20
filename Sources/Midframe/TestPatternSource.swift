import CoreGraphics
import CoreText
import CoreVideo
import Foundation
import QuartzCore
import VideoToolbox

/// A stand-in for a console and capture card: a moving test scene rendered at `gameFPS` and sent in a `signalHz`
/// signal, so a 30 fps "game" arrives as every frame twice at 60 Hz, like a PS5 through a capture card. Optional
/// noise imitates a cheap card. Lets Midframe be tried, and tested, without any hardware.
final class TestPatternSource: FrameSource, @unchecked Sendable {
    let width: Int
    let height: Int
    let gameFPS: Int
    let signalHz: Int
    let noise: Int
    private let deliverQueue: DispatchQueue
    private let renderQueue = DispatchQueue(label: "midframe.testpattern", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var tick = 0
    private var gameFrame = 0
    private var scene: CVPixelBuffer?
    private let bgraPool: CVPixelBufferPool
    private let yuvPool: CVPixelBufferPool
    private let transfer: VTPixelTransferSession
    private var random: UInt64 = 0x9E3779B97F4A7C15
    var volume: Float = 1

    var formatDescription: String { "Test pattern \(width)×\(height), \(gameFPS) fps game in \(signalHz) Hz" }

    init(width: Int = 1920, height: Int = 1080, gameFPS: Int = 30, signalHz: Int = 60, noise: Int = 0,
         deliverQueue: DispatchQueue) {
        self.width = width
        self.height = height
        self.gameFPS = gameFPS
        self.signalHz = signalHz
        self.noise = noise
        self.deliverQueue = deliverQueue
        bgraPool = Self.pool(width, height, kCVPixelFormatType_32BGRA)
        yuvPool = Self.pool(width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        var transfer: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        self.transfer = transfer!
        VTSessionSetProperty(self.transfer, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                             value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTSessionSetProperty(self.transfer, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries,
                             value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(self.transfer, key: kVTPixelTransferPropertyKey_DestinationTransferFunction,
                             value: kCVImageBufferTransferFunction_ITU_R_709_2)
    }

    private static func pool(_ w: Int, _ h: Int, _ format: OSType) -> CVPixelBufferPool {
        let attributes: [String: Any] = [
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        return pool!
    }

    func start(deliver: @escaping (CVPixelBuffer, Double, Bool?) -> Void) throws {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: renderQueue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / signalHz), leeway: .nanoseconds(0))
        let repeats = max(1, signalHz / gameFPS)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let isNew = self.tick % repeats == 0
            self.tick += 1
            if isNew || self.scene == nil {
                self.gameFrame += 1
                self.scene = self.drawScene(time: Double(self.gameFrame) / Double(self.gameFPS), frame: self.gameFrame)
            }
            guard let scene = self.scene, let frame = self.toYUV(scene) else { return }
            let arrival = CACurrentMediaTime()
            self.deliverQueue.async { deliver(frame, arrival, isNew) }
        }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    // MARK: - Drawing

    private func drawScene(time t: Double, frame: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, bgraPool, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                        | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        let w = CGFloat(width), h = CGFloat(height), s = h / 1080

        // Background gradient.
        let colors = [CGColor(red: 0.05, green: 0.07, blue: 0.16, alpha: 1), CGColor(red: 0.22, green: 0.08, blue: 0.28, alpha: 1)]
        if let gradient = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: h), options: [])
        }

        // A scrolling grid: steady motion everywhere, like a camera pan.
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
        context.setLineWidth(2 * s)
        let spacing = 120 * s
        let shift = CGFloat((t * 240).truncatingRemainder(dividingBy: Double(spacing)))
        var x = -spacing + shift
        while x < w { context.move(to: CGPoint(x: x, y: 0)); context.addLine(to: CGPoint(x: x, y: h)); x += spacing }
        var y = CGFloat(0)
        while y < h { context.move(to: CGPoint(x: 0, y: y)); context.addLine(to: CGPoint(x: w, y: y)); y += spacing }
        context.strokePath()

        // A fast ball: the hard case for interpolation.
        let ball = CGPoint(x: w / 2 + CGFloat(sin(t * 1.7)) * 0.4 * w, y: h / 2 + CGFloat(cos(t * 2.3)) * 0.28 * h)
        context.setFillColor(CGColor(red: 1, green: 0.55, blue: 0.1, alpha: 1))
        context.fillEllipse(in: CGRect(x: ball.x - 60 * s, y: ball.y - 60 * s, width: 120 * s, height: 120 * s))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fillEllipse(in: CGRect(x: ball.x - 22 * s, y: ball.y + 14 * s, width: 30 * s, height: 30 * s))

        // A spinning bar: rotation, which plain blending gets wrong.
        context.saveGState()
        context.translateBy(x: w * 0.5, y: h * 0.5)
        context.rotate(by: CGFloat(t * .pi / 2))
        context.setFillColor(CGColor(red: 0.2, green: 0.85, blue: 0.95, alpha: 0.9))
        context.fill(CGRect(x: -300 * s, y: -14 * s, width: 600 * s, height: 28 * s))
        context.restoreGState()

        // Static HUD text and a fast ticker (like scrolling subtitles).
        drawText("MIDFRAME TEST PATTERN · game frame \(frame)", at: CGPoint(x: 40 * s, y: h - 80 * s), size: 44 * s, in: context)
        let ticker = "Generated frames sit halfway between real ones — watch the ball, the bar and this line."
        let tickerX = w - CGFloat((t * 600).truncatingRemainder(dividingBy: Double(w + 2400 * s)))
        drawText(ticker, at: CGPoint(x: tickerX, y: 60 * s), size: 40 * s, in: context)
        return buffer
    }

    private func drawText(_ text: String, at point: CGPoint, size: CGFloat, in context: CGContext) {
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
        let attributes = [kCTFontAttributeName: font,
                          kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 1)] as CFDictionary
        guard let string = CFAttributedStringCreate(nil, text as CFString, attributes) else { return }
        let line = CTLineCreateWithAttributedString(string)
        context.textPosition = point
        CTLineDraw(line, context)
    }

    /// A fresh 4:2:0 copy of the scene for every tick, with noise if asked for, like a card delivering each copy.
    private func toYUV(_ scene: CVPixelBuffer) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, yuvPool, &buffer)
        guard let buffer, VTPixelTransferSessionTransferImage(transfer, from: scene, to: buffer) == noErr else { return nil }
        if noise > 0 { addNoise(to: buffer) }
        return buffer
    }

    private func addNoise(to buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return }
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let span = UInt64(noise * 2 + 1)
        for row in 0..<height {
            let line = bytes + row * rowBytes
            for column in 0..<width {
                random ^= random << 13; random ^= random >> 7; random ^= random << 17
                let value = Int(line[column]) + Int(random % span) - noise
                line[column] = UInt8(clamping: value)
            }
        }
    }
}
