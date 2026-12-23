import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Small typed helpers over the Core Audio property API.
enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ s: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: element)
    }

    static func get<T>(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var addr = addr, value = initial, size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0) }
        return status == noErr ? value : nil
    }

    static func defaultOutput() -> (id: AudioObjectID, uid: String, rate: Double)? {
        guard let id = get(system, address(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(0)), id != 0,
              let rate = get(id, address(kAudioDevicePropertyNominalSampleRate), Float64(0)), rate > 0 else { return nil }
        guard let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
        return (id, uid, rate)
    }

    struct Device: Identifiable, Equatable {
        let id: AudioObjectID, uid: String, name: String
        let hasInput: Bool, hasOutput: Bool, isVirtual: Bool, isBluetooth: Bool
    }

    static func devices() -> [Device] {
        ids(kAudioHardwarePropertyDevices).compactMap { id in
            guard let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName),
                  !uid.hasPrefix("soundz."), !uid.hasPrefix("CADefaultDeviceAggregate") else { return nil }
            func streams(_ scope: AudioObjectPropertyScope) -> Bool {
                var addr = address(kAudioDevicePropertyStreams, scope), size: UInt32 = 0
                return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr && size > 0
            }
            let transport = get(id, address(kAudioDevicePropertyTransportType), UInt32(0))
            return Device(id: id, uid: uid, name: name,
                          hasInput: streams(kAudioObjectPropertyScopeInput), hasOutput: streams(kAudioObjectPropertyScopeOutput),
                          isVirtual: transport == kAudioDeviceTransportTypeVirtual,
                          isBluetooth: transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE)
        }
    }

    /// Switches the whole Mac to this output, exactly like choosing it in Control Center.
    static func setDefaultOutput(_ device: AudioObjectID) throws {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice), id = device
        let status = AudioObjectSetPropertyData(system, &addr, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &id)
        if status != noErr { throw TapError(step: "switch the output device", status: status) }
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector), value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func ids(_ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var addr = address(selector), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    /// Hardware volume in dB, or nil for devices without a volume control (HDMI, some DACs).
    static func volumeDB(_ device: AudioObjectID) -> Float? {
        for element: UInt32 in [kAudioObjectPropertyElementMain, 1] {
            if let v = get(device, address(kAudioDevicePropertyVolumeDecibels, kAudioObjectPropertyScopeOutput, element), Float32(0)),
               v.isFinite { return v }
        }
        return nil
    }

    static func ownProcess() -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid(), object = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(system, &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != 0 ? object : nil
    }

    /// Whether any other app currently has an output stream open.
    static func otherAppsPlaying() -> Bool {
        let me = ownProcess()
        return ids(kAudioHardwarePropertyProcessObjectList).contains { $0 != me && (get($0, address(kAudioProcessPropertyIsRunningOutput), UInt32(0)) ?? 0) != 0 }
    }
}

struct TapError: LocalizedError {
    let step: String, status: OSStatus
    var errorDescription: String? { "Couldn't \(step) (error \(status))" }
}

/// Taps everything the Mac plays except this app, and plays the processed copy on the output device.
///
/// With `live == false` it only listens: the original sound is left alone and nothing is played. That lets us prove
/// audio is really arriving (i.e. permission was granted) before muting anything, so a denied prompt can't silence the Mac.
final class SystemTap: @unchecked Sendable {
    struct Config: Equatable { var uid: String; var rate: Double; var live: Bool }

    private final class Flag: Sendable { let value = Atomic<Bool>(false) }
    private let heard = Flag()
    var heardAudio: Bool { heard.value.load(ordering: .relaxed) }

    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?

    init(_ config: Config, shared: SharedState) throws {
        do { try start(config, shared) } catch { stop(); throw error }
    }
    deinit { stop() }

    private func check(_ status: OSStatus, _ step: String) throws {
        if status != noErr { throw TapError(step: step, status: status) }
    }

    private func start(_ config: Config, _ shared: SharedState) throws {
        // Excluding ourselves is essential: otherwise we would process our own output in a loop.
        guard let me = HAL.ownProcess() else { throw TapError(step: "identify this app to Core Audio", status: -1) }
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
        description.uuid = UUID()
        description.name = "Soundz"
        description.isPrivate = true
        description.muteBehavior = config.live ? .mutedWhenTapped : .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tap), "tap system audio")

        let device: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Soundz",
            kAudioAggregateDeviceUIDKey: "soundz.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: config.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: config.uid]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(device as CFDictionary, &aggregate), "create the audio device")

        let processor = Processor(sampleRate: Float(config.rate), shared: shared)
        let live = config.live, heard = heard
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { _, input, _, output, _ in
            Self.render(input, output, processor, live: live, heard: heard)
        }, "create the audio callback")
        try check(AudioDeviceStart(aggregate, proc), "start audio")
    }

    func stop() {
        if aggregate != kAudioObjectUnknown {
            if let proc { AudioDeviceStop(aggregate, proc); AudioDeviceDestroyIOProcID(aggregate, proc) }
            AudioHardwareDestroyAggregateDevice(aggregate)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        proc = nil
        aggregate = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    private static func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>,
                               _ processor: Processor, live: Bool, heard: Flag) {
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outs = UnsafeMutableAudioBufferListPointer(output)
        for o in outs { if let d = o.mData { memset(d, 0, Int(o.mDataByteSize)) } }

        // The device's own inputs (a headset mic, say) come first; the tap is always the last stream.
        guard ins.count > 0, outs.count > 0 else { return }
        let source = ins[ins.count - 1]
        guard let src = source.mData?.assumingMemoryBound(to: Float.self), source.mNumberChannels > 0 else { return }
        let inStep = Int(source.mNumberChannels)
        let inFrames = Int(source.mDataByteSize) / (4 * inStep)

        if !live {
            for i in 0..<(inFrames * inStep) where src[i] != 0 { heard.value.store(true, ordering: .relaxed); break }
            return
        }

        let first = outs[0]
        guard let left = first.mData?.assumingMemoryBound(to: Float.self), first.mNumberChannels > 0 else { return }
        let outStep = Int(first.mNumberChannels)
        // Right channel: second interleaved channel, else the second mono stream, else none (mono device).
        var right: UnsafeMutablePointer<Float>?
        if outStep >= 2 { right = left + 1 }
        else if outs.count > 1, outs[1].mNumberChannels == 1 { right = outs[1].mData?.assumingMemoryBound(to: Float.self) }

        for i in 0..<min(inFrames, Int(first.mDataByteSize) / (4 * outStep)) {
            var l = src[i * inStep]
            var r = inStep >= 2 ? src[i * inStep + 1] : l
            processor.process(&l, &r)
            if let right { left[i * outStep] = l; right[i * outStep] = r }
            else { left[i] = (l + r) * 0.5 }
        }
    }
}
