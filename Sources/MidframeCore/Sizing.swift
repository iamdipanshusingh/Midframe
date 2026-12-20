/// How sharp generated frames are, which trades against latency.
public enum GenerationQuality: String, CaseIterable, Sendable, Identifiable {
    /// Generate at up to 1080p, Apple's limit for low-latency interpolation.
    case sharp
    /// Generate at 720p: about 3x faster, so about 8 ms less delay; generated frames are softer.
    case fast

    public var id: String { rawValue }

    public var targetHeight: Int {
        switch self {
        case .sharp: return 1080
        case .fast: return 720
        }
    }

    public var label: String {
        switch self {
        case .sharp: return "Sharp · 1080p"
        case .fast: return "Fast · 720p"
        }
    }
}

public struct PixelSize: Sendable, Equatable, Hashable, CustomStringConvertible {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var description: String { "\(width)×\(height)" }
}

public enum ProcessingSize {
    /// The largest even size with the input's aspect ratio that is at most `targetHeight` tall and within the frame
    /// processor's limits. Never larger than the input.
    public static func fit(input: PixelSize, targetHeight: Int, maxDimension: Int, maxPixels: Int) -> PixelSize {
        let w = Double(input.width), h = Double(input.height)
        guard w > 0, h > 0 else { return input }
        var scale = 1.0
        scale = min(scale, Double(targetHeight) / h)
        scale = min(scale, Double(maxDimension) / max(w, h))
        scale = min(scale, (Double(maxPixels) / (w * h)).squareRoot())
        func even(_ v: Double) -> Int { max(2, Int((v + 1e-6).rounded(.down)) & ~1) }
        return PixelSize(width: even(w * scale), height: even(h * scale))
    }

    /// The largest rectangle with the source's aspect ratio that fits in `container`, centred.
    public static func aspectFit(source: PixelSize, container: PixelSize) -> (x: Int, y: Int, size: PixelSize) {
        guard source.width > 0, source.height > 0, container.width > 0, container.height > 0 else {
            return (0, 0, container)
        }
        let scale = min(Double(container.width) / Double(source.width), Double(container.height) / Double(source.height))
        let w = min(container.width, Int((Double(source.width) * scale).rounded()))
        let h = min(container.height, Int((Double(source.height) * scale).rounded()))
        return ((container.width - w) / 2, (container.height - h) / 2, PixelSize(width: w, height: h))
    }
}
