import CoreMedia
import CoreVideo
import Foundation
import MidframeCore
import VideoToolbox

/// Makes the in-between frame for each pair of real frames with Apple's low-latency frame interpolation
/// (VideoToolbox `VTLowLatencyFrameInterpolation`, macOS 26+).
///
/// Owned by the pipeline queue: call every method there. Starting a session loads an ML model, which can take
/// seconds the first time, so that happens on a background queue while the picture keeps playing.
final class FrameGenerator {
    enum State: Equatable {
        case off
        case loading(PixelSize)
        case ready(PixelSize)
        case failed(String)
    }

    private struct Key: Equatable {
        let input: PixelSize
        let quality: GenerationQuality
    }

    /// A started VideoToolbox session and the buffer pools sized for it.
    private final class Session: @unchecked Sendable {
        let processor = VTFrameProcessor()
        let size: PixelSize
        let sourcePool: CVPixelBufferPool
        let destinationPool: CVPixelBufferPool

        init(size: PixelSize) throws {
            guard let configuration = VTLowLatencyFrameInterpolationConfiguration(
                frameWidth: size.width, frameHeight: size.height, numberOfInterpolatedFrames: 1) else {
                throw GeneratorError("this Mac refused \(size) for frame generation")
            }
            let format = configuration.supportedPixelFormats.first ?? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            sourcePool = try Self.makePool(configuration.sourcePixelBufferAttributes, size: size, format: format)
            destinationPool = try Self.makePool(configuration.destinationPixelBufferAttributes, size: size, format: format)
            try processor.startSession(configuration: configuration)
            self.size = size
        }

        private static func makePool(_ required: [String: Any], size: PixelSize, format: OSType) throws -> CVPixelBufferPool {
            var attributes = required
            attributes[kCVPixelBufferWidthKey as String] = size.width
            attributes[kCVPixelBufferHeightKey as String] = size.height
            attributes[kCVPixelBufferPixelFormatTypeKey as String] = format
            attributes[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
            attributes[kCVPixelBufferMetalCompatibilityKey as String] = true
            let poolAttributes = [kCVPixelBufferPoolMinimumBufferCountKey as String: 4]
            var pool: CVPixelBufferPool?
            let status = CVPixelBufferPoolCreate(nil, poolAttributes as CFDictionary, attributes as CFDictionary, &pool)
            guard status == kCVReturnSuccess, let pool else { throw GeneratorError("buffer pool failed (\(status))") }
            return pool
        }

        func makeBuffer(from pool: CVPixelBufferPool) -> CVPixelBuffer? {
            var buffer: CVPixelBuffer?
            // Cap the pool so a stall can't grow memory without bound.
            let aux = [kCVPixelBufferPoolAllocationThresholdKey as String: 12] as CFDictionary
            guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, aux, &buffer) == kCVReturnSuccess else {
                return nil
            }
            return buffer
        }

        func end() { processor.endSession() }
    }

    struct GeneratorError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// Apple's limits for low-latency interpolation on this Mac (macOS 27 reports them; earlier, 1080p is the documented cap).
    static let limits: (maxDimension: Int, maxPixels: Int) = {
        if #available(macOS 27.0, *),
           let dimension = VTLowLatencyFrameInterpolationConfiguration.maximumDimension(forSpatialScaleFactor: 1),
           let pixels = VTLowLatencyFrameInterpolationConfiguration.maximumPixelCount(forSpatialScaleFactor: 1),
           dimension > 0, pixels > 0 {
            return (dimension, pixels)
        }
        return (1920, 1920 * 1080)
    }()

    static var isSupported: Bool { VTLowLatencyFrameInterpolationConfiguration.isSupported }

    private let ownerQueue: DispatchQueue
    private let setupQueue = DispatchQueue(label: "midframe.generator.setup", qos: .userInitiated)
    private let transfer: VTPixelTransferSession?
    private var session: Session?
    private var currentKey: Key?
    private var pendingKey: Key?
    private(set) var state: State = .off
    /// Increases every time a new session becomes ready, so callers can tell a fresh (still warming up) session.
    private(set) var sessionEpoch = 0

    init(ownerQueue: DispatchQueue) {
        self.ownerQueue = ownerQueue
        var transfer: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        if let transfer {
            VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
            VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_RealTime, value: kCFBooleanTrue)
        }
        self.transfer = transfer
    }

    var isReady: Bool { session != nil }
    var processingSize: PixelSize? { session?.size }

    /// Starts (or restarts) the session for an input size and quality; `enabled: false` shuts it down.
    func configure(input: PixelSize?, quality: GenerationQuality, enabled: Bool) {
        dispatchPrecondition(condition: .onQueue(ownerQueue))
        guard enabled, let input, Self.isSupported else {
            shutDown()
            state = Self.isSupported ? .off : .failed("Frame generation needs macOS 26 on Apple silicon")
            return
        }
        let key = Key(input: input, quality: quality)
        guard key != currentKey, key != pendingKey else { return }
        shutDown()
        pendingKey = key
        let size = ProcessingSize.fit(input: input, targetHeight: quality.targetHeight,
                                      maxDimension: Self.limits.maxDimension, maxPixels: Self.limits.maxPixels)
        state = .loading(size)
        setupQueue.async { [weak self] in
            let result = Result { try Session(size: size) }
            guard let self else {
                if case .success(let session) = result { session.end() }
                return
            }
            self.ownerQueue.async {
                guard self.pendingKey == key else {
                    // Settings changed while the model loaded.
                    if case .success(let session) = result { self.setupQueue.async { session.end() } }
                    return
                }
                self.pendingKey = nil
                switch result {
                case .success(let session):
                    self.session = session
                    self.currentKey = key
                    self.sessionEpoch += 1
                    self.state = .ready(size)
                case .failure(let error):
                    self.state = .failed(error.localizedDescription)
                }
            }
        }
    }

    private func shutDown() {
        pendingKey = nil
        currentKey = nil
        if let old = session {
            session = nil
            setupQueue.async { old.end() }
        }
    }

    /// Copies (and if needed scales) a captured frame into a buffer the frame processor accepts. Copying also returns
    /// the capture card's buffer to it straight away.
    func prepare(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        guard let session, let transfer, let destination = session.makeBuffer(from: session.sourcePool) else { return nil }
        guard VTPixelTransferSessionTransferImage(transfer, from: source, to: destination) == noErr else { return nil }
        return destination
    }

    /// Generates the frame halfway between `previous` and `current` (both from `prepare`). The completion runs on a
    /// VideoToolbox queue with the new frame or the reason it failed.
    func interpolate(previous: CVPixelBuffer, previousTime: Double, current: CVPixelBuffer, currentTime: Double,
                     completion: @escaping (Result<CVPixelBuffer, Error>) -> Void) {
        guard let session else { return completion(.failure(GeneratorError("not ready"))) }
        guard let output = session.makeBuffer(from: session.destinationPool) else {
            return completion(.failure(GeneratorError("no free output buffer")))
        }
        func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 1_000_000) }
        guard let previousFrame = VTFrameProcessorFrame(buffer: previous, presentationTimeStamp: time(previousTime)),
              let currentFrame = VTFrameProcessorFrame(buffer: current, presentationTimeStamp: time(currentTime)),
              let outputFrame = VTFrameProcessorFrame(buffer: output,
                                                      presentationTimeStamp: time((previousTime + currentTime) / 2)),
              let parameters = VTLowLatencyFrameInterpolationParameters(
                sourceFrame: currentFrame, previousFrame: previousFrame,
                interpolationPhase: [0.5], destinationFrames: [outputFrame]) else {
            return completion(.failure(GeneratorError("frames or parameters refused")))
        }
        session.processor.process(parameters: parameters) { _, error in
            // `session` is captured, so the processor stays alive until this request finishes even if replaced.
            withExtendedLifetime(session) { completion(error.map { .failure($0) } ?? .success(output)) }
        }
    }
}
