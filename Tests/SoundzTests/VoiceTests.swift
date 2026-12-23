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

struct MicCase: Sendable { var rate = 48000.0, burst = 512, drift = 1.0, jitter = 0.0, hz = 300.0, limit = -50.0 }

/// Everything in the output that isn't the tone, in dB relative to it: wobble, roughness and dropouts all show up here.
@Test(arguments: [
    MicCase(), MicCase(drift: 1.0003), MicCase(drift: 0.9997), MicCase(rate: 24000, burst: 480),
    MicCase(rate: 24000, burst: 1024), MicCase(rate: 24000, burst: 1024, hz: 5000), MicCase(rate: 24000, burst: 480, drift: 1.0003, hz: 5000),
    MicCase(rate: 24000, burst: 480, jitter: 0.06, limit: -45),          // AirPods: packets arrive up to 60 ms late
]) func voiceStaysClean(_ c: MicCase) {
    let ring = VoiceRing(rate: c.rate), n = 256
    var random = SystemRandomNumberGenerator()
    var out: [Float] = [], block = [Float](repeating: 0, count: n), chunk = [Float](repeating: 0, count: c.burst)
    var written = 0, due = 0.0
    while Double(out.count) < c.rate * 40 {
        let now = Double(out.count) / c.rate
        while due <= now {
            for i in 0..<c.burst { chunk[i] = 0.3 * Float(sin(2 * .pi * c.hz * Double(written + i) / c.rate)) }
            ring.write(chunk, c.burst, stride: 1)
            written += c.burst
            due = Double(written) / c.rate / c.drift + (c.jitter > 0 ? Double.random(in: 0...c.jitter, using: &random) : 0)
        }
        ring.read(&block, n)
        out += block
    }
    let tail = Array(out.suffix(Int(c.rate * 15))), w = Int(c.rate / 10)
    /// Exact least-squares fit of a tone at `f`: its two amplitudes, the energy, and the energy left unexplained.
    func fit(_ start: Int, _ count: Int, _ f: Double) -> (c: Double, s: Double, energy: Double, rest: Double) {
        var xc = 0.0, xs = 0.0, cc = 0.0, ss = 0.0, cs = 0.0, e = 0.0
        for i in 0..<count {
            let x = Double(tail[start + i]), p = 2 * .pi * f * Double(i) / c.rate, u = cos(p), v = sin(p)
            xc += x * u; xs += x * v; cc += u * u; ss += v * v; cs += u * v; e += x * x
        }
        let det = cc * ss - cs * cs, a = (xc * ss - xs * cs) / det, b = (xs * cc - xc * cs) / det
        return (a, b, e, e - a * xc - b * xs)
    }
    var junk = 0.0, total = 0.0, pitches: [Double] = []
    for start in stride(from: 0, to: tail.count - w, by: w) {
        // Find the tone's exact pitch in this window from how its phase moves between the two halves.
        let half = w / 2, one = fit(start, half, c.hz), two = fit(start + half, half, c.hz)
        let turn = atan2(-two.s, two.c) - atan2(-one.s, one.c) - 2 * .pi * c.hz * Double(half) / c.rate
        let f = c.hz + remainder(turn, 2 * .pi) / (2 * .pi * Double(half) / c.rate)
        let best = fit(start, w, f)
        junk += max(best.rest, 0)
        total += best.energy
        pitches.append(1200 * log2(f / c.hz))
    }
    let db = 10 * log10(max(junk, 1e-12) / total)
    let wander = pitches.max()! - pitches.min()!            // in cents; people notice roughly 5
    print("CLEAN \(c.rate) burst \(c.burst) drift \(c.drift) jitter \(c.jitter) \(c.hz) Hz: \(db) dB, wander \(wander) cents")
    #expect(db < c.limit && wander < 1)
}
