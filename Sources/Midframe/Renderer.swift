import CoreVideo
import Foundation
import Metal
import MetalFX
import MidframeCore
import simd

/// Draws video frames with Metal: YCbCr → RGB, MetalFX spatial upscaling to the screen's size, then letterboxing.
///
/// Thread-safe for one rendering thread at a time; settings may be changed from any thread.
final class Renderer: @unchecked Sendable {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let textureCache: CVMetalTextureCache
    private let yuvPipeline: MTLRenderPipelineState
    private let rgbPipeline: MTLRenderPipelineState
    private var scalers: [String: MTLFXSpatialScaler] = [:]
    private var textures: [String: MTLTexture] = [:]

    private let settingsLock = NSLock()
    private var _upscaling = true
    var upscalingEnabled: Bool {
        get { settingsLock.lock(); defer { settingsLock.unlock() }; return _upscaling }
        set { settingsLock.lock(); _upscaling = newValue; settingsLock.unlock() }
    }

    static let pixelFormat = MTLPixelFormat.bgra8Unorm

    struct RenderError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// What the last draw did, for the stats overlay.
    struct DrawInfo {
        var source: PixelSize
        var output: PixelSize
        var upscaled: Bool
    }

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw RenderError(message: "No Metal device")
        }
        self.device = device
        self.commandQueue = queue
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { throw RenderError(message: "No Metal texture cache") }
        self.textureCache = cache

        let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        func pipeline(_ fragment: String) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: "quad_vertex")
            d.fragmentFunction = library.makeFunction(name: fragment)
            d.colorAttachments[0].pixelFormat = Self.pixelFormat
            return try device.makeRenderPipelineState(descriptor: d)
        }
        yuvPipeline = try pipeline("yuv_fragment")
        rgbPipeline = try pipeline("rgb_fragment")
    }

    /// Encodes drawing `frame` into `target`, aspect-fitted with black bars. Objects that must live until the GPU is
    /// done are appended to `keepAlive`.
    @discardableResult
    func encode(frame: CVPixelBuffer, into target: MTLTexture, commandBuffer: MTLCommandBuffer,
                keepAlive: inout [AnyObject]) -> DrawInfo? {
        guard let planes = yuvTextures(frame, keepAlive: &keepAlive) else { return nil }
        let source = PixelSize(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
        let container = PixelSize(width: target.width, height: target.height)
        let fit = ProcessingSize.aspectFit(source: source, container: container)
        var params = Self.colorParameters(for: frame)

        // MetalFX handles up to 2x; anything beyond that is finished by the final bilinear draw.
        let scaledSize = PixelSize(width: min(fit.size.width, source.width * 2),
                                   height: min(fit.size.height, source.height * 2))
        let wantsUpscale = upscalingEnabled && scaledSize.width > source.width * 21 / 20
        if wantsUpscale, let scaler = scaler(from: source, to: scaledSize),
           let rgb = texture("rgb", source, usage: [.renderTarget, .shaderRead, scaler.colorTextureUsage]),
           let upscaled = texture("upscaled", scaledSize, usage: [.shaderRead, scaler.outputTextureUsage]) {
            // 1. YCbCr → RGB at source size.
            draw(pipeline: yuvPipeline, into: rgb, rect: (0, 0, source), commandBuffer: commandBuffer, clear: false) {
                $0.setFragmentTexture(planes.luma, index: 0)
                $0.setFragmentTexture(planes.chroma, index: 1)
                $0.setFragmentBytes(&params, length: MemoryLayout<ColorParameters>.stride, index: 0)
            }
            // 2. MetalFX spatial upscale.
            scaler.colorTexture = rgb
            scaler.outputTexture = upscaled
            scaler.inputContentWidth = source.width
            scaler.inputContentHeight = source.height
            scaler.encode(commandBuffer: commandBuffer)
            // 3. Place it on screen.
            draw(pipeline: rgbPipeline, into: target, rect: (fit.x, fit.y, fit.size), commandBuffer: commandBuffer, clear: true) {
                $0.setFragmentTexture(upscaled, index: 0)
            }
            return DrawInfo(source: source, output: fit.size, upscaled: true)
        }

        draw(pipeline: yuvPipeline, into: target, rect: (fit.x, fit.y, fit.size), commandBuffer: commandBuffer, clear: true) {
            $0.setFragmentTexture(planes.luma, index: 0)
            $0.setFragmentTexture(planes.chroma, index: 1)
            $0.setFragmentBytes(&params, length: MemoryLayout<ColorParameters>.stride, index: 0)
        }
        return DrawInfo(source: source, output: fit.size, upscaled: false)
    }

    // MARK: - Pieces

    private func draw(pipeline: MTLRenderPipelineState, into target: MTLTexture, rect: (x: Int, y: Int, size: PixelSize),
                      commandBuffer: MTLCommandBuffer, clear: Bool, bind: (MTLRenderCommandEncoder) -> Void) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = clear ? .clear : .dontCare
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        let w = Float(target.width), h = Float(target.height)
        var ndc = SIMD4<Float>(Float(rect.x) / w * 2 - 1,                              // left
                               1 - Float(rect.y + rect.size.height) / h * 2,           // bottom
                               Float(rect.x + rect.size.width) / w * 2 - 1,            // right
                               1 - Float(rect.y) / h * 2)                              // top
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&ndc, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        bind(encoder)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }

    private func yuvTextures(_ buffer: CVPixelBuffer, keepAlive: inout [AnyObject]) -> (luma: MTLTexture, chroma: MTLTexture)? {
        guard CVPixelBufferGetPlaneCount(buffer) == 2 else { return nil }
        func plane(_ index: Int, _ format: MTLPixelFormat) -> MTLTexture? {
            var cvTexture: CVMetalTexture?
            let w = CVPixelBufferGetWidthOfPlane(buffer, index), h = CVPixelBufferGetHeightOfPlane(buffer, index)
            guard CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, buffer, nil, format, w, h, index, &cvTexture)
                    == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
            keepAlive.append(cvTexture)
            return texture
        }
        guard let luma = plane(0, .r8Unorm), let chroma = plane(1, .rg8Unorm) else { return nil }
        keepAlive.append(buffer)
        return (luma, chroma)
    }

    private func scaler(from input: PixelSize, to output: PixelSize) -> MTLFXSpatialScaler? {
        let key = "\(input)>\(output)"
        if let cached = scalers[key] { return cached }
        guard MTLFXSpatialScalerDescriptor.supportsDevice(device) else { return nil }
        let d = MTLFXSpatialScalerDescriptor()
        d.inputWidth = input.width
        d.inputHeight = input.height
        d.outputWidth = output.width
        d.outputHeight = output.height
        d.colorTextureFormat = Self.pixelFormat
        d.outputTextureFormat = Self.pixelFormat
        d.colorProcessingMode = .perceptual // video is gamma-encoded
        guard let scaler = d.makeSpatialScaler(device: device) else { return nil }
        if scalers.count > 8 { scalers.removeAll() }
        scalers[key] = scaler
        return scaler
    }

    private func texture(_ name: String, _ size: PixelSize, usage: MTLTextureUsage) -> MTLTexture? {
        let key = "\(name) \(size) \(usage.rawValue)"
        if let cached = textures[key] { return cached }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.pixelFormat, width: size.width,
                                                         height: size.height, mipmapped: false)
        d.usage = usage
        d.storageMode = .private
        guard let texture = device.makeTexture(descriptor: d) else { return nil }
        if textures.count > 16 { textures.removeAll() }
        textures[key] = texture
        return texture
    }

    // MARK: - Colour

    /// rgb = matrix * (ycbcr - offset), matching the Metal struct below.
    struct ColorParameters {
        var matrix: simd_float3x3
        var offset: SIMD3<Float>
    }

    static func colorParameters(for buffer: CVPixelBuffer) -> ColorParameters {
        let fullRange = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let matrixName = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let bt601 = matrixName == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        let rows: [SIMD3<Float>] = bt601
            ? [SIMD3(1, 0, 1.402), SIMD3(1, -0.344136, -0.714136), SIMD3(1, 1.772, 0)]
            : [SIMD3(1, 0, 1.5748), SIMD3(1, -0.187324, -0.468124), SIMD3(1, 1.8556, 0)]
        let yScale: Float = fullRange ? 1 : 255.0 / 219.0
        let cScale: Float = fullRange ? 1 : 255.0 / 224.0
        let matrix = simd_float3x3(rows: rows) * simd_float3x3(diagonal: SIMD3(yScale, cScale, cScale))
        let offset = SIMD3<Float>(fullRange ? 0 : 16.0 / 255.0, 128.0 / 255.0, 128.0 / 255.0)
        return ColorParameters(matrix: matrix, offset: offset)
    }

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct QuadOut { float4 position [[position]]; float2 uv; };

    // A rectangle given in normalised device coordinates: (left, bottom, right, top).
    vertex QuadOut quad_vertex(uint id [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
        float2 positions[4] = { float2(rect.x, rect.w), float2(rect.z, rect.w), float2(rect.x, rect.y), float2(rect.z, rect.y) };
        float2 uvs[4] = { float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 1) };
        QuadOut out;
        out.position = float4(positions[id], 0, 1);
        out.uv = uvs[id];
        return out;
    }

    struct ColorParameters { float3x3 matrix; float3 offset; };

    constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);

    fragment float4 yuv_fragment(QuadOut in [[stage_in]],
                                 texture2d<float> luma [[texture(0)]],
                                 texture2d<float> chroma [[texture(1)]],
                                 constant ColorParameters &p [[buffer(0)]]) {
        float3 ycbcr = float3(luma.sample(linearSampler, in.uv).r, chroma.sample(linearSampler, in.uv).rg);
        return float4(saturate(p.matrix * (ycbcr - p.offset)), 1);
    }

    fragment float4 rgb_fragment(QuadOut in [[stage_in]], texture2d<float> image [[texture(0)]]) {
        return float4(image.sample(linearSampler, in.uv).rgb, 1);
    }
    """
}
