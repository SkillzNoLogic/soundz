import AVFoundation
import Observation

struct VoiceProfile: Codable, Equatable {
    var gains = [Float](repeating: 0, count: VoiceBands.count)
    /// Semitones.
    var pitch: Float = 0
    /// nil = the Mac's default microphone.
    var microphone: String?
}

struct VoicePreset: Identifiable {
    let id: String, gains: [Float], pitch: Float
    static let all: [VoicePreset] = [
        .init(id: "Natural", gains: [0, 0, 0, 0, 0, 0, 0, 0], pitch: 0),
        .init(id: "Deep", gains: [2, 6, 3, -2, -2, 1, 1, 0], pitch: 0),
        .init(id: "Warm", gains: [-2, 3, 4, 0, -2, 0, -1, -2], pitch: 0),
        .init(id: "Clear", gains: [-10, -3, -2, -3, 0, 4, 4, 2], pitch: 0),
        .init(id: "Radio", gains: [-4, 5, 1, -4, 0, 4, 5, 3], pitch: 0),
        .init(id: "Phone", gains: [-12, -12, -8, 3, 8, 6, -12, -12], pitch: 0),
        .init(id: "High", gains: [-8, -5, -1, 0, 1, 2, 3, 2], pitch: 4),
    ]
}

@MainActor @Observable final class VoiceModel {
    enum Status: Equatable { case off, starting, live, noDriver, noPermission, failed(String) }
    enum Sample { case none, recording, ready, playing }
    static let sampleSeconds = 5.0

    var profile: VoiceProfile {
        didSet {
            guard profile != oldValue else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(profile), forKey: "voice")
            chain?.apply(profile); player?.apply(profile)
            if profile.microphone != oldValue.microphone { reconcile() }
        }
    }
    /// Deliberately not saved: the app never opens the microphone by itself at launch.
    var enabled = false { didSet { if enabled != oldValue { retryAfter = .distantPast; permission(); reconcile() } } }
    private(set) var status: Status = .off
    private(set) var sample: Sample = .none
    private(set) var sampleError: String?
    private(set) var microphones: [HAL.Device] = []
    private(set) var installing = false
    private(set) var driverInstalled = MicDriver.isInstalled

    @ObservationIgnored let level = SharedFloat(0)
    private struct Route: Equatable { var mic: String; var out: AudioObjectID }
    @ObservationIgnored private var route: Route?
    @ObservationIgnored private var capture: MicCapture?
    @ObservationIgnored private var chain: VoiceChain?
    @ObservationIgnored private var busy = false
    @ObservationIgnored private var retryAfter = Date.distantPast
    @ObservationIgnored private let queue = DispatchQueue(label: "soundz.voice")
    @ObservationIgnored private var timer: Timer?

    @ObservationIgnored private var recording: VoiceSample?
    @ObservationIgnored private var player: VoiceChain?
    @ObservationIgnored private var playerDevice = AudioObjectID(0)
    @ObservationIgnored private var sampleTask: Task<Void, Never>?

    init() {
        let saved = UserDefaults.standard.data(forKey: "voice").flatMap { try? JSONDecoder().decode(VoiceProfile.self, from: $0) }
        var profile = saved.flatMap { $0.gains.count == VoiceBands.count ? $0 : nil } ?? VoiceProfile()
        // In 1.0 these presets also shifted the pitch, which sounded artificial.
        for (id, pitch) in [("Deep", -2), ("Radio", -0.5)] as [(String, Float)] where profile.pitch == pitch {
            if VoicePreset.all.contains(where: { $0.id == id && $0.gains == profile.gains }) { profile.pitch = 0 }
        }
        self.profile = profile
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        reconcile()
    }

    /// The chosen microphone, else the default one. Never a virtual device, which would feed our output back in.
    var microphone: HAL.Device? {
        if let chosen = microphones.first(where: { $0.uid == profile.microphone }) { return chosen }
        let id = HAL.get(HAL.system, HAL.address(kAudioHardwarePropertyDefaultInputDevice), AudioObjectID(0))
        return microphones.first { $0.id == id } ?? microphones.first
    }

    func apply(_ preset: VoicePreset) { profile.gains = preset.gains; profile.pitch = preset.pitch }
    func matches(_ preset: VoicePreset) -> Bool { profile.gains == preset.gains && profile.pitch == preset.pitch }

    private func permission() {
        guard enabled, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
        Task { _ = await AVCaptureDevice.requestAccess(for: .audio); reconcile() }
    }

    // MARK: Live voice

    /// Same idea as Model.reconcile: compare what should run with what does, once a second and on every change.
    private func reconcile() {
        let devices = HAL.devices()
        let mics = devices.filter { $0.hasInput && !$0.isVirtual }
        let feed = MicDriver.feed()
        if mics != microphones { microphones = mics }
        if sample == .playing, let output = HAL.defaultOutput()?.id, output != playerDevice { play() }
        if busy || installing { return }

        let access = AVCaptureDevice.authorizationStatus(for: .audio)
        var wanted: Route?
        if enabled, access == .authorized, let mic = microphone, let feed { wanted = .init(mic: mic.uid, out: feed) }
        // Engines stop themselves when a device disappears or changes format.
        let healthy = route == nil || (capture?.isRunning == true && chain?.isRunning == true)

        if wanted == route, healthy {
            let new: Status = if !enabled { .off }
                else if feed == nil { .noDriver }
                else if access == .denied || access == .restricted { .noPermission }
                else if microphone == nil { .failed("No microphone found") }
                else if route != nil { .live }
                else { .starting }
            if new != status { status = new }
            return
        }
        if wanted != nil, Date() < retryAfter { return }

        busy = true
        if wanted != nil { status = .starting }
        let oldCapture = capture, oldChain = chain, settings = profile, level = level
        let mic = microphone?.id, out = feed
        capture = nil; chain = nil
        queue.async {
            oldCapture?.stop(); oldChain?.stop()
            level.value = 0
            var result: Result<(MicCapture, VoiceChain), Error>?
            if wanted != nil, let mic, let out {
                result = Result {
                    var ring: VoiceRing!
                    let capture = try MicCapture(device: mic) { rate in
                        let r = VoiceRing(rate: rate)
                        ring = r
                        return { data, frames, stride in
                            r.write(data, frames, stride: stride)
                            var peak: Float = 0
                            for i in 0..<frames { peak = max(peak, abs(data[i * stride])) }
                            level.value = max(peak, level.value * 0.85)
                        }
                    }
                    let r = ring!
                    do { return (capture, try VoiceChain(rate: capture.rate, device: out, settings: settings) { r.read($0, $1) }) }
                    catch { capture.stop(); throw error }
                }
            }
            let finished = result
            DispatchQueue.main.async { MainActor.assumeIsolated { self.finish(wanted, finished) } }
        }
    }

    private func finish(_ wanted: Route?, _ result: Result<(MicCapture, VoiceChain), Error>?) {
        busy = false
        route = nil
        switch result {
        case .success(let (c, v)):
            capture = c; chain = v; route = wanted
            v.apply(profile)                         // settings may have moved while starting
        case .failure(let error):
            retryAfter = Date().addingTimeInterval(3)
            status = .failed(error.localizedDescription)
            return
        case nil: break
        }
        reconcile()
    }

    // MARK: Virtual microphone

    func installDriver() { changeDriver { try await MicDriver.install() } }
    func removeDriver() { enabled = false; changeDriver { try await MicDriver.remove() } }

    private func changeDriver(_ work: @escaping () async throws -> Void) {
        guard !installing else { return }
        installing = true
        driverError = nil
        stopSample()
        Task {
            do {
                try await work()
                try? await Task.sleep(for: .seconds(2))         // let the audio system come back
            } catch is CancellationError {
            } catch { driverError = error.localizedDescription }
            installing = false
            driverInstalled = MicDriver.isInstalled
            reconcile()
        }
    }
    private(set) var driverError: String?

    // MARK: Try it out

    /// Records a few seconds, then loops them so you can hear each change. Recording first instead of monitoring live
    /// means speakers can't feed back into the microphone.
    func record() {
        stopSample()
        sampleError = nil
        sampleTask = Task {
            guard await AVCaptureDevice.requestAccess(for: .audio) else { sampleError = "Microphone access is off"; return }
            guard !Task.isCancelled else { return }
            guard let mic = microphone else { sampleError = "No microphone found"; return }
            do {
                var made: VoiceSample!
                let capture = try MicCapture(device: mic.id) { rate in
                    let s = VoiceSample(rate: rate, seconds: Self.sampleSeconds)
                    made = s
                    return { s.write($0, $1, stride: $2) }
                }
                defer { capture.stop() }
                recording = made
                sample = .recording
                let deadline = Date().addingTimeInterval(Self.sampleSeconds + 3)
                while !made.isFull, Date() < deadline, !Task.isCancelled { try? await Task.sleep(for: .seconds(0.05)) }
                if made.count == 0 { recording = nil; sample = .none; sampleError = "The microphone sent no sound"; return }
                if Task.isCancelled { return }
            } catch { recording = nil; sample = .none; sampleError = error.localizedDescription; return }
            play()
        }
    }

    var recordProgress: Double { recording.map { Double($0.count) / Double($0.capacity) } ?? 0 }

    func play() {
        guard let recording, let output = HAL.defaultOutput() else { return }
        player?.stop()
        recording.rewind()
        do {
            player = try VoiceChain(rate: recording.rate, device: output.id, settings: profile) { recording.read($0, $1) }
            playerDevice = output.id
            sample = .playing
        } catch { sample = .ready; sampleError = error.localizedDescription }
    }

    func stopSample() {
        sampleTask?.cancel()
        player?.stop(); player = nil
        sample = recording == nil ? .none : .ready
    }
}
