import MidframeCore
import SwiftUI

/// The floating control strip at the top of the window.
struct ControlBar: View {
    let model: AppModel
    let controller: AppController

    var body: some View {
        HStack(spacing: 14) {
            Picker("Source", selection: binding(\.videoSelection, controller.selectVideo)) {
                ForEach(model.videoDevices) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .frame(width: 230)

            Picker("Audio", selection: binding(\.audioSelection, controller.selectAudio)) {
                ForEach(model.audioDevices) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .frame(width: 190)
            .disabled(model.videoSelection == DeviceOption.testPatternID)

            Button(model.isRunning ? "Stop" : "Start") { controller.toggleRunning() }
                .buttonStyle(.borderedProminent)

            Divider().frame(height: 18)

            Toggle("Frame Gen", isOn: binding(\.frameGeneration, controller.setFrameGeneration))
                .toggleStyle(.switch)

            Picker("Quality", selection: binding(\.quality, controller.setQuality)) {
                ForEach(GenerationQuality.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 210)
            .help("Sharp generates in-between frames at 1080p; Fast at 720p with about 8 ms less delay.")

            Toggle("MetalFX", isOn: binding(\.upscaling, controller.setUpscaling))
                .toggleStyle(.switch)
                .help("Upscale to your screen with MetalFX instead of plain scaling.")

            Toggle("Stats", isOn: binding(\.showStats, controller.setShowStats))
                .toggleStyle(.switch)

            Image(systemName: "speaker.wave.2.fill").foregroundStyle(.secondary)
            Slider(value: binding(\.volume, controller.setVolume), in: 0...1)
                .frame(width: 80)
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .opacity(model.controlsVisible ? 1 : 0)
        .animation(.easeInOut(duration: 0.25), value: model.controlsVisible)
    }

    private func binding<Value>(_ keyPath: KeyPath<AppModel, Value>, _ set: @escaping (Value) -> Void) -> Binding<Value> {
        Binding(get: { model[keyPath: keyPath] }, set: { set($0) })
    }
}

/// Live numbers in the corner, and messages for the user.
struct StatsOverlay: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let message = model.statusMessage {
                Text(message)
                    .font(.callout)
                    .padding(8)
                    .background(.red.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
            }
            if model.showStats && model.isRunning {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { Text($0.element) }
                }
                .font(.system(size: 11, design: .monospaced))
                .padding(10)
                .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .foregroundStyle(.white)
    }

    private var lines: [String] {
        let s = model.stats
        var lines = [s.mode]
        if !s.source.isEmpty { lines.append("Source   \(s.source)") }
        lines.append(String(format: "Input    %@ · %.1f fps · game %.1f fps", s.inputSize, s.inputFPS, s.gameFPS))
        lines.append(String(format: "Output   %.1f fps (%.0f generated) · pacing ±%.1f ms",
                            s.outputFPS, s.generatedPerSecond, s.pacingJitterMs))
        lines.append(String(format: "Latency  +%.0f ms frame gen · %.0f ms arrival → screen", s.addedDelayMs, s.latencyMs))
        if s.generationMsP50 > 0 {
            lines.append(String(format: "Gen      %@ · %.1f ms (p95 %.1f)", s.processingSize, s.generationMsP50, s.generationMsP95))
        }
        if !s.upscaler.isEmpty { lines.append("Scale    \(s.upscaler)") }
        if s.skipped > 0 || s.late > 0 { lines.append("Skipped  \(s.skipped) · late \(s.late)") }
        if let accuracy = s.cadenceAccuracy { lines.append(String(format: "Cadence  %.1f%% correct", accuracy * 100)) }
        return lines
    }
}

/// Shown in the middle of the window before anything is playing.
struct IdleHint: View {
    let model: AppModel

    var body: some View {
        if !model.isRunning {
            VStack(spacing: 8) {
                Text("Midframe").font(.system(size: 34, weight: .semibold))
                Text("Pick your capture card (or the test pattern) above and press Start  ⌘↩")
                    .foregroundStyle(.secondary)
                Text("PS5: video output 1080p (or 1440p with a 1440p card), HDR off.")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(.white)
        }
    }
}
