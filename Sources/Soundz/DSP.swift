import Foundation
import Synchronization

/// The eight bands everything in the app is organised around.
enum Bands {
    static let centers: [Float] = [60, 150, 400, 1000, 2500, 5000, 9000, 14000]
    static let labels = ["60", "150", "400", "1k", "2.5k", "5k", "9k", "14k"]
    static let count = centers.count

    /// Where the limiter actually works: every band centre plus the midpoint between neighbours, so it follows the
    /// drawn curve. Even indices are the bands.
    static let points: [Float] = (0..<(2 * count - 1)).map { i in
        i % 2 == 0 ? centers[i / 2] : sqrtf(centers[i / 2] * centers[i / 2 + 1])
    }
    /// Distance to the neighbouring points, in octaves.
    static let spacing: [Float] = points.indices.map { i in
        let up = i + 1 < points.count ? log2f(points[i + 1] / points[i]) : log2f(points[i] / points[i - 1])
        let down = i > 0 ? log2f(points[i] / points[i - 1]) : up
        return (up + down) / 2
    }
}

/// A float the UI and the audio thread can share without locks.
final class SharedFloat: Sendable {
    private let bits: Atomic<UInt32>
    init(_ v: Float = 0) { bits = Atomic(v.bitPattern) }
    var value: Float {
        get { Float(bitPattern: bits.load(ordering: .relaxed)) }
        set { bits.store(newValue.bitPattern, ordering: .relaxed) }
    }
}

func dbToLinear(_ db: Float) -> Float { powf(10, db / 20) }
func linearToDB(_ x: Float) -> Float { 20 * log10f(max(x, 1e-6)) }
/// One-pole smoothing coefficient for a time constant.
func smoothing(_ seconds: Float, _ rate: Float) -> Float { 1 - expf(-1 / (seconds * rate)) }

struct Biquad {
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    var l1: Float = 0, l2: Float = 0, r1: Float = 0, r2: Float = 0

    @inline(__always) mutating func left(_ x: Float) -> Float {
        let y = b0 * x + l1
        l1 = b1 * x - a1 * y + l2
        l2 = b2 * x - a2 * y
        return y
    }
    @inline(__always) mutating func right(_ x: Float) -> Float {
        let y = b0 * x + r1
        r1 = b1 * x - a1 * y + r2
        r2 = b2 * x - a2 * y
        return y
    }

    /// Gain in dB at angular frequency `w`. Double precision: at low frequencies these terms almost cancel out.
    func gainDB(at w: Double) -> Float {
        func power(_ c0: Float, _ c1: Float, _ c2: Float) -> Double {
            let re = Double(c0) + Double(c1) * cos(w) + Double(c2) * cos(2 * w)
            let im = Double(c1) * sin(w) + Double(c2) * sin(2 * w)
            return re * re + im * im
        }
        return Float(10 * log10(power(b0, b1, b2) / power(1, a1, a2)))
    }

    /// RBJ band-pass, 0 dB at the centre.
    mutating func setBandpass(cosw: Float, alpha: Float) {
        let a0 = 1 + alpha
        b0 = alpha / a0; b1 = 0; b2 = -alpha / a0
        a1 = -2 * cosw / a0; a2 = (1 - alpha) / a0
    }
    /// RBJ peaking EQ.
    mutating func setPeaking(cosw: Float, alpha: Float, gainDB: Float) {
        let a = powf(10, gainDB / 40)
        let a0 = 1 + alpha / a
        b0 = (1 + alpha * a) / a0; b1 = -2 * cosw / a0; b2 = (1 - alpha * a) / a0
        a1 = b1; a2 = (1 - alpha / a) / a0
    }
}

/// Settings and meters shared between the UI and whichever processor is currently live.
final class SharedState: Sendable {
    let ceilings = Bands.centers.map { _ in SharedFloat(0) }
    /// Current system volume relative to the volume used in the hearing test, dB.
    let volumeOffset = SharedFloat(0)
    let leveller = SharedFloat(1)

    let levels = Bands.centers.map { _ in SharedFloat(-90) }
    let reduction = SharedFloat(0)
    let levellerGain = SharedFloat(0)
    let loudness = SharedFloat(-90)

    func clearMeters() {
        levels.forEach { $0.value = -90 }
        reduction.value = 0; levellerGain.value = 0; loudness.value = -90
    }
}

/// leveller → per-band limiter → peak limiter. Runs on the audio thread: no locks, no allocation.
final class Processor {
    private static let block = 32
    private let n = Bands.points.count
    private let shared: SharedState
    private let rate: Float

    private let detect: UnsafeMutablePointer<Biquad>
    private let shape: UnsafeMutablePointer<Biquad>
    private let env: UnsafeMutablePointer<Float>
    private let cut: UnsafeMutablePointer<Float>
    private let cosw: UnsafeMutablePointer<Float>
    private let alpha: UnsafeMutablePointer<Float>
    private let need: UnsafeMutablePointer<Float>
    private let solved: UnsafeMutablePointer<Float>
    /// spill[b * n + c]: how much of band c's cut also lands on band b's centre (0...1).
    private let spill: UnsafeMutablePointer<Float>

    private let envUp: Float, envDown: Float, cutUp: Float, cutDown: Float
    private let fastC: Float, slowC: Float, gainC: Float, limitDown: Float
    private var counter = 0
    private var fast: Float = 0, slow: Float = 0        // mean-square loudness, 0.4 s and 3 s
    private var levelDB: Float = 0, gainTarget: Float = 1, gain: Float = 1
    private var limit: Float = 1

    init(sampleRate: Float, shared: SharedState) {
        rate = sampleRate
        self.shared = shared
        detect = .allocate(capacity: n); detect.initialize(repeating: Biquad(), count: n)
        shape = .allocate(capacity: n); shape.initialize(repeating: Biquad(), count: n)
        env = .allocate(capacity: n); env.initialize(repeating: 0, count: n)
        cut = .allocate(capacity: n); cut.initialize(repeating: 0, count: n)
        cosw = .allocate(capacity: n); cosw.initialize(repeating: 0, count: n)
        alpha = .allocate(capacity: n); alpha.initialize(repeating: 0, count: n)
        need = .allocate(capacity: n); need.initialize(repeating: 0, count: n)
        solved = .allocate(capacity: n); solved.initialize(repeating: 0, count: n)
        spill = .allocate(capacity: n * n); spill.initialize(repeating: 0, count: n * n)
        for b in 0..<n {
            // Bluetooth call mode can run at 16 kHz, so keep every centre below Nyquist.
            let w = 2 * Float.pi * min(Bands.points[b], sampleRate * 0.45) / sampleRate
            func width(_ octaves: Float) -> Float { sinf(w) * sinhf(logf(2) / 2 * octaves * w / sinf(w)) }
            cosw[b] = cosf(w)
            // Overlapping filters give a smooth curve with no dips between points.
            alpha[b] = width(Bands.spacing[b] * 1.8)
            // Wider than the spacing so a tone between two points is still measured at nearly full level.
            detect[b].setBandpass(cosw: cosw[b], alpha: width(Bands.spacing[b] * 2.4))
        }
        for c in 0..<n {
            var probe = Biquad()
            probe.setPeaking(cosw: cosw[c], alpha: alpha[c], gainDB: -10)
            for b in 0..<n { spill[b * n + c] = probe.gainDB(at: 2 * .pi * Double(min(Bands.points[b], sampleRate * 0.45) / sampleRate)) / -10 }
        }
        let blockRate = sampleRate / Float(Self.block)
        envUp = smoothing(0.001, sampleRate); envDown = smoothing(0.08, sampleRate)
        cutUp = smoothing(0.002, blockRate); cutDown = smoothing(0.12, blockRate)
        fastC = smoothing(0.4, sampleRate); slowC = smoothing(3, sampleRate)
        gainC = smoothing(0.05, sampleRate); limitDown = smoothing(0.1, sampleRate)
    }

    deinit {
        detect.deallocate(); shape.deallocate(); env.deallocate()
        cut.deallocate(); cosw.deallocate(); alpha.deallocate()
        need.deallocate(); solved.deallocate(); spill.deallocate()
    }

    @inline(__always) func process(_ left: inout Float, _ right: inout Float) {
        let power = (left * left + right * right) * 0.5
        fast += fastC * (power - fast)
        slow += slowC * (power - slow)
        gain += gainC * (gainTarget - gain)
        var l = left * gain, r = right * gain

        for b in 0..<n {
            let a = max(abs(detect[b].left(l)), abs(detect[b].right(r)))
            env[b] += (a > env[b] ? envUp : envDown) * (a - env[b])
        }
        counter += 1
        if counter == Self.block { counter = 0; update() }

        for b in 0..<n { l = shape[b].left(l); r = shape[b].right(r) }

        // Final safety limiter: the output can never clip.
        let need = min(1, 0.97 / max(abs(l), abs(r), 1e-9))
        limit = need < limit ? need : limit + limitDown * (need - limit)
        left = l * limit
        right = r * limit
    }

    private func update() {
        let offset = shared.volumeOffset.value
        for b in 0..<n {
            let level = linearToDB(env[b]) - 3 + offset     // peak → RMS, at the volume you hear
            let ceiling = (shared.ceilings[b / 2].value + shared.ceilings[(b + 1) / 2].value) / 2
            // Midpoints use the average of their neighbours. The top of the chart means "no limit".
            let want = ceiling >= 0 ? 0 : max(0, min(40, level - ceiling))
            need[b] += (want > need[b] ? cutUp : cutDown) * (want - need[b])
        }
        // Neighbouring filters overlap, so find cuts whose combined effect at each centre is what that band needs.
        for _ in 0..<4 {     // starts from the previous answer, so a few passes are enough
            for b in 0..<n {
                var others: Float = 0
                for c in 0..<n where c != b { others += spill[b * n + c] * solved[c] }
                solved[b] = max(0, need[b] - others)
            }
        }
        for b in 0..<n {
            cut[b] += cutUp * (-solved[b] - cut[b])
            shape[b].setPeaking(cosw: cosw[b], alpha: alpha[b], gainDB: cut[b])
        }
        var worst: Float = 0
        for b in 0..<n {
            var total: Float = 0
            for c in 0..<n { total += spill[b * n + c] * cut[c] }
            if b % 2 == 0 { shared.levels[b / 2].value = linearToDB(env[b]) - 3 + offset + total }
            worst = min(worst, total)
        }
        shared.reduction.value = -worst
        updateLeveller(dt: Float(Self.block) / rate)
    }

    /// Slowly evens out quiet and loud passages; holds still during silence.
    private func updateLeveller(dt: Float) {
        let fastDB = 10 * log10f(fast + 1e-12), slowDB = 10 * log10f(slow + 1e-12)
        shared.loudness.value = max(-90, fastDB)
        var want: Float = 0
        if shared.leveller.value > 0 {
            if fastDB < -55 { want = levelDB } else {
                let mid = (shared.ceilings[2].value + shared.ceilings[3].value + shared.ceilings[4].value) / 3
                let target = max(-30, min(-16, mid - 6))
                want = max(-9, min(6, (target - slowDB) * 0.7))
            }
        }
        levelDB = want < levelDB ? max(want, levelDB - 8 * dt) : min(want, levelDB + 2 * dt)
        gainTarget = dbToLinear(levelDB)
        shared.levellerGain.value = levelDB
    }
}
