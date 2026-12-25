import Testing
@testable import MidframeCore

let appleLimit = (dimension: 1920, pixels: 1920 * 1080)

@Test func processingSizeKeeps1080pAndShrinks1440p() {
    let p1080 = ProcessingSize.fit(input: PixelSize(width: 1920, height: 1080), targetHeight: 1080,
                                   maxDimension: appleLimit.dimension, maxPixels: appleLimit.pixels)
    #expect(p1080 == PixelSize(width: 1920, height: 1080))
    let p1440 = ProcessingSize.fit(input: PixelSize(width: 2560, height: 1440), targetHeight: 1080,
                                   maxDimension: appleLimit.dimension, maxPixels: appleLimit.pixels)
    #expect(p1440 == PixelSize(width: 1920, height: 1080))
    let fast = ProcessingSize.fit(input: PixelSize(width: 1920, height: 1080), targetHeight: 720,
                                  maxDimension: appleLimit.dimension, maxPixels: appleLimit.pixels)
    #expect(fast == PixelSize(width: 1280, height: 720))
}

@Test func processingSizeRespectsPixelLimitForOddAspect() {
    let wide = ProcessingSize.fit(input: PixelSize(width: 3440, height: 1440), targetHeight: 1080,
                                  maxDimension: appleLimit.dimension, maxPixels: appleLimit.pixels)
    #expect(wide.width <= 1920 && wide.width * wide.height <= appleLimit.pixels)
    #expect(wide.width % 2 == 0 && wide.height % 2 == 0)
}

@Test func aspectFitCentresAndLetterboxes() {
    let fit = ProcessingSize.aspectFit(source: PixelSize(width: 1920, height: 1080),
                                       container: PixelSize(width: 2560, height: 1600))
    #expect(fit.size == PixelSize(width: 2560, height: 1440))
    #expect(fit.x == 0 && fit.y == 80)
}

@Test func formatRankingPrefersUncompressed60OverEverything() {
    let formats = [
        CaptureFormatInfo(width: 3840, height: 2160, maxFPS: 30, fourCC: "jpeg"),
        CaptureFormatInfo(width: 1920, height: 1080, maxFPS: 60, fourCC: "jpeg"),
        CaptureFormatInfo(width: 1920, height: 1080, maxFPS: 60, fourCC: "yuvs"),
        CaptureFormatInfo(width: 1920, height: 1080, maxFPS: 60, fourCC: "420v"),
        CaptureFormatInfo(width: 1920, height: 1080, maxFPS: 30, fourCC: "420v"),
    ]
    #expect(FormatRanking.bestIndex(of: formats, maxHeight: 1440) == 3)
}

@Test func formatRankingTakesNative1440pWhenTheCardHasIt() {
    let formats = [
        CaptureFormatInfo(width: 1920, height: 1080, maxFPS: 60, fourCC: "420v"),
        CaptureFormatInfo(width: 2560, height: 1440, maxFPS: 60, fourCC: "420v"),
        CaptureFormatInfo(width: 3840, height: 2160, maxFPS: 60, fourCC: "420v"),
    ]
    #expect(FormatRanking.bestIndex(of: formats, maxHeight: 1440) == 1)
    #expect(FormatRanking.bestIndex(of: formats, maxHeight: 1080) == 0)
}

@Test func audioMatchFindsTheCardsOwnAudio() {
    let audio = ["MacBook Pro Microphone", "Kreo Lynx Audio", "USB3 Audio"]
    #expect(DeviceMatcher.bestAudioMatch(videoName: "Kreo Lynx Video", audioNames: audio) == 1)
    #expect(DeviceMatcher.bestAudioMatch(videoName: "USB3 Video", audioNames: audio) == 2)
    #expect(DeviceMatcher.bestAudioMatch(videoName: "USB Video", audioNames: audio) == nil)
}

@Test func compressedModeListedAs420vLosesToUncompressed() {
    // The Kreo Lynx's two modes: macOS shows both as uncompressed, but the second is decoded MJPEG ("dmb1").
    let formats = [
        CaptureFormatInfo(width: 1920, height: 1080, maxFPS: 60, fourCC: "yuvs"),
        CaptureFormatInfo(width: 1920, height: 1080, maxFPS: 60, fourCC: "dmb1"),
    ]
    #expect(FormatRanking.bestIndex(of: formats, maxHeight: 1440) == 0)
}
