/// A capture format as the card reports it, reduced to what matters for choosing one.
public struct CaptureFormatInfo: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var maxFPS: Double
    /// The format's four-character media subtype, e.g. "420v", "yuvs", "jpeg".
    public var fourCC: String

    public init(width: Int, height: Int, maxFPS: Double, fourCC: String) {
        self.width = width
        self.height = height
        self.maxFPS = maxFPS
        self.fourCC = fourCC
    }

    public var isCompressed: Bool {
        ["jpeg", "dmb1", "mjpg", "avc1", "hvc1"].contains(fourCC.lowercased())
    }
}

public enum FormatRanking {
    /// Picks the best capture format, in this order of importance:
    /// 1. a true 60 fps signal (needed to see a 30 fps game's repeated frames),
    /// 2. uncompressed (MJPEG adds blocky artefacts that interpolation then smears),
    /// 3. the tallest picture up to `maxHeight` (the screen's height; 1440p cards give native 1440p),
    /// 4. 4:2:0 formats the frame processor takes directly.
    public static func bestIndex(of formats: [CaptureFormatInfo], maxHeight: Int) -> Int? {
        formats.indices.max { score(formats[$0], maxHeight: maxHeight) < score(formats[$1], maxHeight: maxHeight) }
    }

    public static func score(_ f: CaptureFormatInfo, maxHeight: Int) -> Int {
        var score = 0
        if f.maxFPS >= 59 { score += 30_000_000 } else if f.maxFPS >= 29 { score += 10_000_000 }
        if !f.isCompressed { score += 1_000_000 }
        score += min(f.height, maxHeight) * 100
        if f.height > maxHeight { score -= 50_000 }
        switch f.fourCC {
        case "420v": score += 40
        case "420f": score += 35
        case "2vuy", "yuvs": score += 30
        default: break
        }
        return score
    }
}

public enum DeviceMatcher {
    private static let genericWords: Set<String> = [
        "video", "audio", "capture", "usb", "device", "digital", "input", "output", "in", "out", "the",
        "card", "interface", "microphone", "mic", "camera", "cam", "hd", "uvc",
    ]

    /// Lower-cased words of a device name with generic words removed, so "Kreo Lynx Video" → ["kreo", "lynx"].
    public static func tokens(_ name: String) -> Set<String> {
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return Set(words.filter { !genericWords.contains($0) })
    }

    /// The audio device that belongs to a capture card: the one sharing the most distinctive words with its name.
    public static func bestAudioMatch(videoName: String, audioNames: [String]) -> Int? {
        let wanted = tokens(videoName)
        guard !wanted.isEmpty else { return nil }
        var best: (index: Int, overlap: Int)?
        for (i, name) in audioNames.enumerated() {
            let overlap = wanted.intersection(tokens(name)).count
            if overlap > 0, overlap > (best?.overlap ?? 0) { best = (i, overlap) }
        }
        return best?.index
    }
}
