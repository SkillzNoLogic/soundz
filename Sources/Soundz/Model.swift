import AppKit
import CoreAudio
import Observation

struct Profile: Codable, Equatable {
    /// Highest level allowed per band, dBFS RMS. 0 = no limit.
    var ceilings = [Float](repeating: -12, count: Bands.count)
    var tested = false
    var enabled = false
    var leveller = true
    /// Volume and device used during the test, so limits keep meaning the same loudness when the volume changes.
    var testVolumeDB: Float?
    var testDevice: String?
}

@MainActor @Observable final class Model {
    enum Screen { case intro, testing, main }
    enum Status: Equatable { case off, starting, waiting, noAudio, running, conflict, failed(String) }

    var screen: Screen
    private(set) var status: Status = .off
    var profile: Profile {
        didSet {
            guard profile != oldValue else { return }
            save(); push()
            if profile.enabled != oldValue.enabled { retryAfter = .distantPast; reconcile() }
        }
    }

    private(set) var outputs: [HAL.Device] = []
    private(set) var output: AudioObjectID = 0

    func choose(output id: AudioObjectID) {
        do { try HAL.setDefaultOutput(id) } catch { status = .failed(error.localizedDescription) }
        reconcile()
    }

    // Hearing test
    private(set) var order: [Int] = []
    private(set) var position = 0
    private(set) var toneDB: Float = Model.startDB
    private(set) var testError: String?
    static let startDB: Float = -60
    private static let dbPerSecond: Float = 6
    private var testTask: Task<Void, Never>?

    @ObservationIgnored let shared = SharedState()
    @ObservationIgnored private let tones = TonePlayer()
    @ObservationIgnored private let audioQueue = DispatchQueue(label: "soundz.audio")
    @ObservationIgnored private var tap: SystemTap?
    @ObservationIgnored private var current: SystemTap.Config?
    @ObservationIgnored private var busy = false
    @ObservationIgnored private var confirmed = false           // audio has arrived, so permission is granted
    @ObservationIgnored private var listeningSince = Date()
    @ObservationIgnored private var retryAfter = Date.distantPast
    @ObservationIgnored private var timer: Timer?

    init() {
        let saved = UserDefaults.standard.data(forKey: "profile").flatMap { try? JSONDecoder().decode(Profile.self, from: $0) }
        let profile = saved.flatMap { $0.ceilings.count == Bands.count ? $0 : nil } ?? Profile()
        self.profile = profile
        screen = profile.tested ? .main : .intro
        push()

        var addr = HAL.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(HAL.system, &addr, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        // If the audio system restarts, our tap is gone even though nothing else looks different.
        var restarted = HAL.address(kAudioHardwarePropertyServiceRestarted)
        AudioObjectAddPropertyListenerBlock(HAL.system, &restarted, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.current = nil; self?.reconcile() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        reconcile()
    }

    private func save() { UserDefaults.standard.set(try? JSONEncoder().encode(profile), forKey: "profile") }

    private func push() {
        for (i, c) in profile.ceilings.enumerated() { shared.ceilings[i].value = c }
        shared.leveller.value = profile.leveller ? 1 : 0
    }

    // MARK: Audio engine

    /// Compares what should be running with what is, and fixes the difference. Called on every change and twice a second,
    /// which also covers device switches, sample-rate changes and waking from sleep.
    private func reconcile() {
        let output = HAL.defaultOutput()
        let available = HAL.devices().filter(\.hasOutput)
        if available != outputs { outputs = available }
        if let id = output?.id, id != self.output { self.output = id }
        if let output, output.uid == profile.testDevice, let then = profile.testVolumeDB, let now = HAL.volumeDB(output.id) {
            shared.volumeOffset.value = now - then
        } else {
            shared.volumeOffset.value = 0
        }
        if busy { return }
        if tap?.heardAudio == true { confirmed = true }

        // Two apps that both tap and mute everything would process each other's output in a loop.
        let conflict = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.thatindianguy.soundly").isEmpty
        var wanted: SystemTap.Config?
        if profile.enabled, screen != .testing, !conflict, let output {
            wanted = .init(uid: output.uid, rate: output.rate, live: confirmed)
        }

        if wanted == current {
            if !profile.enabled { status = .off }
            else if conflict { status = .conflict }
            else if let current {
                if current.live { status = .running }
                else { status = Date().timeIntervalSince(listeningSince) > 5 && HAL.otherAppsPlaying() ? .noAudio : .waiting }
            } else if output == nil { status = .failed("No output device") }
            return
        }
        if wanted != nil, Date() < retryAfter { return }

        busy = true
        if wanted != nil { status = .starting }
        let old = tap, shared = shared
        tap = nil
        audioQueue.async {
            old?.stop()
            let result = wanted.map { config in Result { try SystemTap(config, shared: shared) } }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.finish(wanted, result) }
            }
        }
    }

    private func finish(_ wanted: SystemTap.Config?, _ result: Result<SystemTap, Error>?) {
        busy = false
        shared.clearMeters()
        switch result {
        case .success(let new): tap = new; current = wanted; listeningSince = Date()
        case .failure(let error):
            current = nil
            retryAfter = Date().addingTimeInterval(3)
            status = .failed(error.localizedDescription)
            return
        case nil: current = nil
        }
        reconcile()
    }

    // MARK: Hearing test

    var testBand: Int? { screen == .testing && order.indices.contains(position) ? order[position] : nil }

    func startTest() {
        testError = nil
        order = Array(0..<Bands.count).shuffled()
        position = 0
        screen = .testing
        reconcile()                                  // stops processing so the tones are heard raw
        pending = [Float](repeating: 0, count: Bands.count)
        runBand()
    }

    @ObservationIgnored private var pending: [Float] = []

    private func runBand() {
        testTask?.cancel()
        toneDB = Self.startDB
        testTask = Task {
            try? await Task.sleep(for: .seconds(0.6))
            let start = Date()
            while !Task.isCancelled, let band = testBand {
                toneDB = Self.startDB + Float(Date().timeIntervalSince(start)) * Self.dbPerSecond
                if toneDB >= TonePlayer.maxDB { answer(limit: 0); return }     // never uncomfortable: no limit
                do { try tones.play(Bands.centers[band], db: toneDB) }
                catch { cancelTest(); testError = error.localizedDescription; return }
                try? await Task.sleep(for: .seconds(1.0 / 30))
            }
        }
    }

    /// Back off a little, because the tone kept rising while you reacted.
    func tooLoud() { if toneDB > Self.startDB { answer(limit: toneDB - 2) } }

    private func answer(limit: Float) {
        guard let band = testBand else { return }
        testTask?.cancel()
        tones.silence()
        pending[band] = max(Self.startDB, limit)
        position += 1
        if position < Bands.count { runBand(); return }

        tones.stop()
        let output = HAL.defaultOutput()
        var p = profile
        p.ceilings = pending
        p.tested = true
        p.enabled = true
        p.testVolumeDB = output.flatMap { HAL.volumeDB($0.id) }
        p.testDevice = output?.uid
        screen = .main
        profile = p
        reconcile()
    }

    func cancelTest() {
        testTask?.cancel()
        tones.stop()
        screen = profile.tested ? .main : .intro
        reconcile()
    }

    /// Plays a band at its current limit so you can hear what you are setting.
    func preview(_ band: Int) {
        do {
            try tones.play(Bands.centers[band], db: profile.ceilings[band] - shared.volumeOffset.value)
            tones.stop(after: 0.8)
        } catch { status = .failed(error.localizedDescription) }
    }

    func reset() {
        profile = Profile()
        screen = .intro
    }
}
