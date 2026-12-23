import AVFoundation
import Testing
@testable import Soundz

/// Runs a sine through the real voice chain offline. Returns the settled level (dBFS RMS) and frequency.
private func voice(hz: Double, _ settings: VoiceProfile, rate: Double = 48000) throws -> (db: Float, hz: Double) {
    nonisolated(unsafe) var n = 0
    let chain = try VoiceChain(rate: rate, device: nil, settings: settings) { out, frames in
        for i in 0..<frames { out[i] = 0.05 * Float(sin(2 * .pi * hz * Double(n) / rate)); n += 1 }
    }
    defer { chain.stop() }
    let format = chain.engine.manualRenderingFormat
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
    var samples: [Float] = []
    while samples.count < Int(rate * 2) {
        #expect(try chain.engine.renderOffline(1024, to: buffer) == .success)
        samples += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
    }
    let tail = samples.suffix(Int(rate))
    let power = tail.reduce(0.0) { $0 + Double($1 * $1) } / Double(tail.count)
    let crossings = zip(tail, tail.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
    return (Float(10 * log10(power + 1e-12)), Double(crossings))
}

@Test(arguments: Array(0..<VoiceBands.count), [24000.0, 48000.0]) func eachDotMovesItsFrequency(band: Int, rate: Double) throws {
    let hz = Double(VoiceBands.centers[band])
    let flat = try voice(hz: hz, VoiceProfile(), rate: rate).db
    for gain: Float in [-10, 8] {
        var s = VoiceProfile()
        s.gains[band] = gain
        let change = try voice(hz: hz, s, rate: rate).db - flat - VoiceChain.headroom(s.gains)
        // The top band is a shelf, which reaches half its gain at its corner frequency.
        let expected = band == VoiceBands.count - 1 ? gain / 2 : gain
        #expect(abs(change - expected) < 1.5, "\(hz) Hz moved \(change) dB instead of \(expected)")
    }
}

@Test func naturalLeavesTheVoiceAlone() throws {
    let out = try voice(hz: 440, VoiceProfile())
    #expect(abs(out.db - 20 * log10(0.05 / Float(2).squareRoot())) < 0.5 && abs(out.hz - 440) < 2, "\(out)")
}

@Test(arguments: [-5, 7] as [Float]) func pitchShifts(semitones: Float) throws {
    var s = VoiceProfile()
    s.pitch = semitones
    let expected = 300 * pow(2, Double(semitones) / 12), got = try voice(hz: 300, s).hz
    #expect(abs(got - expected) < expected * 0.03, "expected \(expected), got \(got)")
}

/// Mic and output clocks that disagree slightly must not cause gaps, even when the mic delivers in bursts.
@Test(arguments: [0.999, 1.0, 1.001]) func ringSurvivesClockDrift(drift: Double) {
    let ring = VoiceRing(rate: 24000)
    var chunk = [Float](repeating: 0, count: 480), out = [Float](repeating: 0, count: 256)
    var written = 0, owed = 0.0, gaps = 0, jumps = 0, last: Float = 0, started = false
    for _ in 0..<(24000 * 60 / 256) {
        owed += 256 * drift
        while owed >= 480 {
            for i in 0..<480 { chunk[i] = 1 + 0.5 * Float(sin(2 * .pi * 200 * Double(written + i) / 24000)) }
            ring.write(chunk, 480, stride: 1)
            written += 480; owed -= 480
        }
        ring.read(&out, 256)
        for x in out {
            if started { if x == 0 { gaps += 1 } else if abs(x - last) > 0.05 { jumps += 1 } }
            if x != 0 { started = true }
            last = x
        }
    }
    #expect(started && gaps == 0 && jumps == 0, "gaps \(gaps) jumps \(jumps)")
}

@Test func sampleLoops() {
    let s = VoiceSample(rate: 1000, seconds: 1)
    let ones = [Float](repeating: 1, count: 3000)
    s.write(ones, 1500, stride: 2)
    #expect(s.isFull && s.count == 1000)
    var out = [Float](repeating: 0, count: 2500)
    s.read(&out, 2500)
    #expect(out[500] == 1 && out[1500] == 1 && out[2499] == 1 && out[1000] == 0)
}

private let virtualDevices = HAL.devices().filter { $0.isVirtual && $0.hasInput && $0.hasOutput }

/// Real devices end to end, using virtual ones so no actual microphone is opened. Skipped if there aren't two.
@Test(.enabled(if: virtualDevices.count >= 2)) func liveRouteRunsOnRealDevices() async throws {
    let heard = SharedFloat(0), played = SharedFloat(0)
    var ring: VoiceRing!
    let capture = try MicCapture(device: virtualDevices[0].id) { rate in
        let r = VoiceRing(rate: rate)
        ring = r
        return { r.write($0, $1, stride: $2); heard.value += Float($1) }
    }
    let r = ring!
    let chain = try VoiceChain(rate: capture.rate, device: virtualDevices[1].id, settings: VoiceProfile()) { r.read($0, $1); played.value += Float($1) }
    try await Task.sleep(for: .seconds(1.5))
    #expect(capture.isRunning && chain.isRunning)
    #expect(capture.rate == HAL.get(virtualDevices[0].id, HAL.address(kAudioDevicePropertyNominalSampleRate), Float64(0)))
    chain.stop(); capture.stop()
    print("ROUTE rate \(capture.rate) heard \(heard.value) played \(played.value)")
    #expect(heard.value > Float(capture.rate) && played.value > Float(capture.rate))
}
