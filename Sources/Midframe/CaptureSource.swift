import AVFoundation
import CoreMedia
import MidframeCore
import QuartzCore

/// Something that produces frames: a capture card, or the built-in test pattern.
protocol FrameSource: AnyObject, Sendable {
    /// Starts delivering frames on the pipeline queue: (frame, arrival host time, truth about newness if known).
    /// May block for a moment (opening a device), so call it off the main thread.
    func start(deliver: @escaping (CVPixelBuffer, Double, Bool?) -> Void) throws
    func stop()
    var volume: Float { get set }
    /// A short description of what is being captured, e.g. "1920×1080 @ 60 fps 420v".
    var formatDescription: String { get }
}

struct CaptureDevices {
    static func video() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera],
                                         mediaType: .video, position: .unspecified).devices
    }

    static func audio() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .microphone],
                                         mediaType: .audio, position: .unspecified).devices
    }
}

/// A capture card (any UVC video device) and, optionally, its audio.
final class CaptureSource: NSObject, FrameSource, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let device: AVCaptureDevice
    private let audioDevice: AVCaptureDevice?
    private let queue: DispatchQueue
    private let maxHeight: Int
    private let videoOutput = AVCaptureVideoDataOutput()
    /// Plays the card's sound straight to the speakers with the least possible delay. The picture is at most about
    /// 30 ms behind it while generating, which is under what people notice (sound may lead picture by ~45 ms).
    private let audioPreview = AVCaptureAudioPreviewOutput()
    private var deliver: ((CVPixelBuffer, Double, Bool?) -> Void)?
    private(set) var formatDescription = ""

    var volume: Float {
        get { audioPreview.volume }
        set { audioPreview.volume = newValue }
    }

    init(device: AVCaptureDevice, audioDevice: AVCaptureDevice?, queue: DispatchQueue, maxHeight: Int) {
        self.device = device
        self.audioDevice = audioDevice
        self.queue = queue
        self.maxHeight = maxHeight
    }

    func start(deliver: @escaping (CVPixelBuffer, Double, Bool?) -> Void) throws {
        self.deliver = deliver
        session.beginConfiguration()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CaptureError("Can't use \(device.localizedName)") }
        session.addInput(input)

        if let audioDevice, let audioInput = try? AVCaptureDeviceInput(device: audioDevice), session.canAddInput(audioInput) {
            session.addInput(audioInput)
            if session.canAddOutput(audioPreview) { session.addOutput(audioPreview) }
        }

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(videoOutput) else { throw CaptureError("Can't read video from \(device.localizedName)") }
        session.addOutput(videoOutput)
        session.commitConfiguration()

        let chosen = applyBestFormat()
        // Ask for 4:2:0 — what the frame processor and the renderer take — so nothing has to convert it twice.
        let native = chosen.map { CMFormatDescriptionGetMediaSubType($0.formatDescription) }
        let pixelFormat = native == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]

        session.startRunning()
        // Some devices reset the format when the session starts; set it again.
        _ = applyBestFormat()
    }

    func stop() {
        session.stopRunning()
        deliver = nil
    }

    @discardableResult
    private func applyBestFormat() -> AVCaptureDevice.Format? {
        let formats = device.formats
        let infos: [CaptureFormatInfo] = formats.map { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let fps = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            // macOS lists a card's MJPEG modes as plain "420v"; this extension says what the card really sends.
            let compressed = CMFormatDescriptionGetExtension(
                format.formatDescription,
                extensionKey: "com.apple.cmio.format_extension.decompressed_from_format_type" as CFString) as? NSNumber
            return CaptureFormatInfo(width: Int(dims.width), height: Int(dims.height), maxFPS: fps,
                                     fourCC: fourCC(compressed?.uint32Value
                                                    ?? CMFormatDescriptionGetMediaSubType(format.formatDescription)))
        }
        guard let index = FormatRanking.bestIndex(of: infos, maxHeight: maxHeight) else { return nil }
        let format = formats[index]
        guard let range = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) else {
            return nil
        }
        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            device.activeVideoMinFrameDuration = range.minFrameDuration
            device.activeVideoMaxFrameDuration = range.minFrameDuration
            device.unlockForConfiguration()
        } catch {
            NSLog("Midframe: couldn't set capture format: \(error)")
        }
        let info = infos[index]
        formatDescription = String(format: "%d×%d @ %.0f fps %@", info.width, info.height, info.maxFPS, info.fourCC)
        return format
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // Scheduled from when the frame reached us, the same clock the display and Metal use.
        deliver?(buffer, CACurrentMediaTime(), nil)
    }

    struct CaptureError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

func fourCC(_ value: FourCharCode) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xff) }
    return String(decoding: bytes, as: UTF8.self)
}
