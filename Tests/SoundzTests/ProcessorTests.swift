import Foundation
import Testing
@testable import Soundz

/// Feeds a sine through the processor and returns the settled output level in dBFS RMS.
private func output(hz: Float, db: Float, limit: Float, offset: Float = 0, leveller: Bool = false) -> (db: Float, peak: Float) {
    let shared = SharedState()
    shared.ceilings.forEach { $0.value = limit }
    shared.volumeOffset.value = offset
    shared.leveller.value = leveller ? 1 : 0
    let rate: Float = 48000, p = Processor(sampleRate: rate, shared: shared)
    let amp = dbToLinear(db) * 1.4142
    var sum: Double = 0, peak: Float = 0
    for i in 0..<96000 {
        var l = amp * Float(sin(2 * Double.pi * Double(hz) * Double(i) / Double(rate))), r = l
        p.process(&l, &r)
        peak = max(peak, abs(l))
        if i >= 48000 { sum += Double(l * l) }
    }
    print("LEVEL \(hz) Hz in \(db) limit \(limit): \(10 * log10(sum / 48000 + 1e-12))")
    return (Float(10 * log10(sum / 48000 + 1e-12)), peak)
}

@Test(arguments: Bands.centers) func loudToneIsHeldAtItsLimit(hz: Float) {
    let out = output(hz: hz, db: -9, limit: -30).db
    #expect(out < -28.5 && out > -36, "\(hz) Hz came out at \(out)")
}

@Test(arguments: [95, 245, 630, 1600, 3500, 6700, 11000] as [Float]) func tonesBetweenBandsAreAlsoHeld(hz: Float) {
    let out = output(hz: hz, db: -9, limit: -30).db
    #expect(out < -27 && out > -36, "\(hz) Hz came out at \(out)")
}

@Test(arguments: Bands.centers) func quietToneIsUntouched(hz: Float) {
    #expect(abs(output(hz: hz, db: -36, limit: -30).db - -36) < 0.3)
}

@Test func topOfChartMeansNoLimit() {
    #expect(abs(output(hz: 1000, db: -6, limit: 0).db - -6) < 0.3)
}

@Test func raisingTheVolumeKeepsTheSameHeardLimit() {
    let quiet = output(hz: 1000, db: -9, limit: -30).db, loud = output(hz: 1000, db: -9, limit: -30, offset: 10).db
    #expect(abs((quiet - loud) - 10) < 1.5)
}

@Test func outputNeverClips() {
    #expect(output(hz: 1000, db: 3, limit: 0, leveller: true).peak <= 0.971)
}
