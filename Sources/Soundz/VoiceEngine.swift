import AVFoundation
import Synchronization

enum VoiceBands {
    static let centers: [Float] = [80, 150, 300, 600, 1200, 2500, 5000, 10000]
    static let labels = ["80", "150", "300", "600", "1.2k", "2.5k", "5k", "10k"]
    static let names = ["Rumble", "Deep", "Warm", "Boxy", "Nasal", "Clear", "Crisp", "Airy"]
    static let count = centers.count
    static let maxGain: Float = 12
}

/// Carries mono audio from the microphone's clock to the output device's clock without locks.
///
/// The two clocks drift, so the reader runs a hair faster or slower to stay in step. The correction is deliberately very
/// slow: reacting to each burst from a Bluetooth mic would be heard as a wobble in the voice.
final class VoiceRing: @unchecked Sendable {
    private static let capacity = 1 << 16, taps = 16, phases = 512
    private let data: UnsafeMutablePointer<Float>
    private let sinc: UnsafeMutablePointer<Float>
    private let written = Atomic<Int>(0)
    private let rate: Float
    // Reader-only state
    private var target: Float                       // samples kept in hand; grows if the mic turns out to be erratic
    private var position = 0.0, fill: Float = 0, primed = false

    init(rate: Double) {
        self.rate = Float(rate)
        target = Float(rate * 0.05)
        data = .allocate(capacity: Self.capacity)
        data.initialize(repeating: 0, count: Self.capacity)
        // Windowed-sinc interpolation. Plain linear interpolation dulls and roughens "s" sounds at 24 kHz.
        sinc = .allocate(capacity: Self.taps * Self.phases)
        for p in 0..<Self.phases {
            var row = (0..<Self.taps).map { k -> Double in
                let x = Double(k - Self.taps / 2 + 1) - Double(p) / Double(Self.phases)
                let window = pow(cos(.pi * x / Double(Self.taps + 1)), 2)
                return (x == 0 ? 1 : sin(.pi * x) / (.pi * x)) * window
            }
            let sum = row.reduce(0, +)
            row = row.map { $0 / sum }
            for k in 0..<Self.taps { sinc[p * Self.taps + k] = Float(row[k]) }
        }
    }
    deinit { data.deallocate(); sinc.deallocate() }

    func write(_ source: UnsafePointer<Float>, _ frames: Int, stride: Int) {
        let start = written.load(ordering: .relaxed)
        for i in 0..<frames { data[(start + i) & (Self.capacity - 1)] = source[i * stride] }
        written.store(start + frames, ordering: .releasing)
    }

    func read(_ out: UnsafeMutablePointer<Float>, _ frames: Int) {
        let end = Double(written.load(ordering: .acquiring)), n = Double(frames)
        if !primed || end - position - n > Double(target + rate * 0.3) {     // starting, or fell far behind
            guard end >= Double(target) + n else { return silence(out, frames) }
            position = end - Double(target) - n
            fill = target
            primed = true
        }
        let left = end - position - n
        if left < Double(Self.taps) + n * 0.01 {    // ran dry: keep more in hand from now on, and refill first
            primed = false
            target = min(target * 1.5, rate * 0.25)
            return silence(out, frames)
        }
        let seconds = Float(frames) / rate
        fill += min(1, seconds / 3) * (Float(left) - fill)
        let step = 1 + Double(max(-0.003, min(0.003, (fill - target) / (rate * 10))))
        for i in 0..<frames {
            let index = Int(position)
            let row = sinc + Int((position - Double(index)) * Double(Self.phases)) * Self.taps
            var sum: Float = 0
            for k in 0..<Self.taps { sum += row[k] * data[(index + k - Self.taps / 2 + 1) & (Self.capacity - 1)] }
            out[i] = sum
            position += step
        }
    }

    private func silence(_ out: UnsafeMutablePointer<Float>, _ frames: Int) { memset(out, 0, frames * 4) }
}

/// A few seconds of raw voice, looped while you adjust the sound.
final class VoiceSample: @unchecked Sendable {
    let rate: Double, capacity: Int
    private let data: UnsafeMutablePointer<Float>
    private let written = Atomic<Int>(0)
    private var playhead = 0                        // reader-only

    init(rate: Double, seconds: Double) {
        self.rate = rate
        capacity = Int(rate * seconds)
        data = .allocate(capacity: capacity)
        data.initialize(repeating: 0, count: capacity)
    }
    deinit { data.deallocate() }

    var count: Int { written.load(ordering: .acquiring) }
    var isFull: Bool { count >= capacity }

    func write(_ source: UnsafePointer<Float>, _ frames: Int, stride: Int) {
        let start = written.load(ordering: .relaxed), n = min(frames, capacity - start)
        for i in 0..<max(0, n) { data[start + i] = source[i * stride] }
        written.store(start + max(0, n), ordering: .releasing)
    }
    func rewind() { playhead = 0 }
    func read(_ out: UnsafeMutablePointer<Float>, _ frames: Int) {
        let end = count
        let fade = Float(rate * 0.01)               // soften the loop point
        for i in 0..<frames {
            guard end > 0 else { out[i] = 0; continue }
            if playhead >= end { playhead = 0 }
            out[i] = data[playhead] * min(1, Float(min(playhead, end - playhead)) / fade)
            playhead += 1
        }
    }
}

/// Runs a callback on one specific audio device. AVAudioEngine can't do this reliably: it tends to stick to, or stop
/// because of, the Mac's default devices.
final class DeviceIO: @unchecked Sendable {
    typealias Callback = @Sendable (UnsafePointer<AudioBufferList>, UnsafeMutablePointer<AudioBufferList>) -> Void
    let device: AudioObjectID
    let rate: Double
    private var proc: AudioDeviceIOProcID?

    private static func currentRate(_ device: AudioObjectID) -> Double? {
        HAL.get(device, HAL.address(kAudioDevicePropertyNominalSampleRate), Float64(0))
    }
    /// False once the device disappears, stops or changes rate, so the owner knows to rebuild.
    var isRunning: Bool {
        proc != nil && Self.currentRate(device) == rate
            && (HAL.get(device, HAL.address(kAudioDevicePropertyDeviceIsRunning), UInt32(0)) ?? 0) != 0
    }

    init(device: AudioObjectID) throws {
        guard let rate = Self.currentRate(device), rate > 0 else { throw TapError(step: "open the audio device", status: -1) }
        self.device = device
        self.rate = rate
    }
    deinit { stop() }

    func start(_ callback: @escaping Callback) throws {
        var status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, input, _, output, _ in callback(input, output) }
        if status == noErr { status = AudioDeviceStart(device, proc) }
        if status != noErr { stop(); throw TapError(step: "start the audio device", status: status) }
    }
    func stop() {
        guard let proc else { return }
        AudioDeviceStop(device, proc)
        AudioDeviceDestroyIOProcID(device, proc)
        self.proc = nil
    }
}

/// Reads one microphone and hands its first channel to `sink` on the audio thread.
final class MicCapture: @unchecked Sendable {
    typealias Sink = @Sendable (UnsafePointer<Float>, _ frames: Int, _ stride: Int) -> Void
    private let io: DeviceIO
    var rate: Double { io.rate }
    var isRunning: Bool { io.isRunning }

    init(device: AudioObjectID, makeSink: (Double) -> Sink) throws {
        io = try DeviceIO(device: device)
        let sink = makeSink(io.rate)
        try io.start { input, _ in
            let first = input.pointee.mBuffers
            guard input.pointee.mNumberBuffers > 0, first.mNumberChannels > 0,
                  let data = first.mData?.assumingMemoryBound(to: Float.self) else { return }
            let channels = Int(first.mNumberChannels)
            sink(data, Int(first.mDataByteSize) / (4 * channels), channels)
        }
    }
    func stop() { io.stop() }
}

/// source → pitch → 8-band EQ → limiter → output.
final class VoiceChain: @unchecked Sendable {
    typealias Source = @Sendable (UnsafeMutablePointer<Float>, _ frames: Int) -> Void
    let engine = AVAudioEngine()
    private let pitch = AVAudioUnitTimePitch()
    private let eq = AVAudioUnitEQ(numberOfBands: VoiceBands.count)
    private let limiter = AVAudioUnitEffect(audioComponentDescription: .init(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    private var io: DeviceIO?
    private static let maxFrames = 4096
    var isRunning: Bool { io?.isRunning ?? engine.isRunning }

    /// The engine only computes; the device callback pulls audio from it. `device == nil` builds the chain without starting it (used for offline rendering in tests).
    init(rate: Double, device: AudioObjectID?, settings: VoiceProfile, source: @escaping Source) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else {
            throw TapError(step: "set up the voice effect", status: -1)
        }
        let io = try device.map(DeviceIO.init)
        guard let outFormat = AVAudioFormat(standardFormatWithSampleRate: io?.rate ?? rate, channels: 1) else {
            throw TapError(step: "set up the voice effect", status: -1)
        }
        try engine.enableManualRenderingMode(io == nil ? .offline : .realtime, format: outFormat,
                                             maximumFrameCount: AVAudioFrameCount(Self.maxFrames))

        let input = AVAudioSourceNode(format: format) { _, _, frames, buffers in
            if let d = buffers.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) { source(d, Int(frames)) }
            return noErr
        }
        let nodes = [input, pitch, eq, limiter]
        nodes.forEach(engine.attach)
        for (a, b) in zip(nodes, nodes.dropFirst()) { engine.connect(a, to: b, format: format) }
        engine.connect(limiter, to: engine.mainMixerNode, format: format)
        for (i, band) in eq.bands.enumerated() {
            band.filterType = i == VoiceBands.count - 1 ? .highShelf : .parametric
            band.frequency = min(VoiceBands.centers[i], Float(rate) * 0.45)
            band.bandwidth = 1
            band.bypass = false
        }
        apply(settings)
        try engine.start()
        if let io { try play(on: io) }
    }

    private func play(on io: DeviceIO) throws {
        guard let mono = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: AVAudioFrameCount(Self.maxFrames)) else {
            throw TapError(step: "set up the voice effect", status: -1)
        }
        nonisolated(unsafe) let render = engine.manualRenderingBlock, buffer = mono
        nonisolated(unsafe) let list = mono.mutableAudioBufferList, samples = mono.floatChannelData![0]
        try io.start { _, output in
            _ = buffer                              // keeps the memory behind `samples` alive
            let outs = UnsafeMutableAudioBufferListPointer(output)
            guard let first = outs.first, first.mNumberChannels > 0 else { return }
            let total = Int(first.mDataByteSize) / (4 * Int(first.mNumberChannels))
            var done = 0
            while done < total {
                let n = min(total - done, Self.maxFrames)
                list.pointee.mBuffers.mDataByteSize = UInt32(n * 4)
                var status: OSStatus = 0
                if render(AVAudioFrameCount(n), list, &status) != .success { memset(samples, 0, n * 4) }
                // Same voice in the first two channels, whether they share a stream or have one each.
                var channel = 0
                for out in outs {
                    let step = Int(out.mNumberChannels)
                    if let d = out.mData?.assumingMemoryBound(to: Float.self), step > 0, Int(out.mDataByteSize) >= total * step * 4 {
                        for c in 0..<step where channel + c < 2 { for i in 0..<n { d[(done + i) * step + c] = samples[i] } }
                    }
                    channel += step
                }
                done += n
            }
        }
        self.io = io
    }

    /// Safe to call while running.
    func apply(_ s: VoiceProfile) {
        for (band, gain) in zip(eq.bands, s.gains) { band.gain = gain }
        // Leave headroom so boosts change the tone more than the volume.
        eq.globalGain = Self.headroom(s.gains)
        pitch.pitch = s.pitch * 100
        pitch.overlap = 16                          // smoother than the default 8 on voices
        pitch.bypass = s.pitch == 0
    }
    static func headroom(_ gains: [Float]) -> Float { -max(0, gains.max() ?? 0) / 2 }
    func stop() { io?.stop(); engine.stop() }
}
