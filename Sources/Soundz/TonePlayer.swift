import AVFoundation

/// Click-free sine tones for the hearing test and for previewing a band.
@MainActor final class TonePlayer {
    /// Loudest tone we will ever play, dBFS RMS.
    static let maxDB: Float = -9

    private let frequency = SharedFloat(1000), amplitude = SharedFloat(0)
    private var engine: AVAudioEngine?
    private var stopTask: Task<Void, Never>?

    func play(_ hz: Float, db: Float) throws {
        stopTask?.cancel()
        frequency.value = hz
        amplitude.value = dbToLinear(min(db, Self.maxDB)) * 1.4142
        if engine?.isRunning != true { try startEngine() }
    }

    func silence() { amplitude.value = 0 }

    func stop(after seconds: Double = 0) {
        stopTask?.cancel()
        stopTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if Task.isCancelled { return }
            silence()
            try? await Task.sleep(for: .seconds(0.2))        // let the fade finish
            if Task.isCancelled { return }
            engine?.stop(); engine = nil
        }
    }

    private func startEngine() throws {
        let engine = AVAudioEngine()
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard rate > 0, let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            throw TapError(step: "find an output device", status: -1)
        }
        let node = Self.makeNode(format, Float(rate), frequency, amplitude)
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
        self.engine = engine
    }

    /// Built outside the main actor so the render block isn't tied to it.
    nonisolated private static func makeNode(_ format: AVAudioFormat, _ rate: Float,
                                             _ frequency: SharedFloat, _ amplitude: SharedFloat) -> AVAudioSourceNode {
        var phase: Float = 0, amp: Float = 0
        let glide = smoothing(0.02, rate)
        return AVAudioSourceNode(format: format) { _, _, frames, buffers in
            let step = frequency.value / rate, target = amplitude.value
            let list = UnsafeMutableAudioBufferListPointer(buffers)
            for i in 0..<Int(frames) {
                amp += glide * (target - amp)
                phase += step
                if phase >= 1 { phase -= 1 }
                let s = sinf(2 * .pi * phase) * amp
                for b in list { b.mData?.assumingMemoryBound(to: Float.self)[i] = s }
            }
            return noErr
        }
    }
}
