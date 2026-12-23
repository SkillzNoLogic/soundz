import SwiftUI

struct VoiceView: View {
    @Environment(VoiceModel.self) private var voice

    var body: some View {
        @Bindable var voice = voice
        VStack(spacing: 14) {
            HStack {
                status
                Spacer()
                Toggle("Use in other apps", isOn: $voice.enabled).toggleStyle(.switch)
            }
            VoiceChart()
            HStack(spacing: 6) {
                ForEach(VoicePreset.all) { preset in
                    Toggle(preset.id, isOn: .init(get: { voice.matches(preset) }, set: { _ in voice.apply(preset) }))
                        .toggleStyle(.button).buttonStyle(.glass)
                }
            }
            HStack(spacing: 12) {
                Text("Pitch")
                Slider(value: $voice.profile.pitch, in: -8...8, step: 0.5) { Text("Pitch") }.labelsHidden()
                Text(voice.profile.pitch == 0 ? "Normal" : String(format: "%+.1f", voice.profile.pitch))
                    .monospacedDigit().frame(width: 56, alignment: .trailing)
                sampleControls
            }
            HStack(spacing: 10) {
                Picker("Microphone", selection: $voice.profile.microphone) {
                    Text("Mac's default").tag(String?.none)
                    ForEach(voice.microphones) { Text($0.name).tag(String?.some($0.uid)) }
                }
                .frame(maxWidth: 290)
                Spacer()
                OutputPicker()
            }
            if voice.microphone?.isBluetooth == true {
                Text("Bluetooth mics sound muffled. Your Mac's own microphone will be much clearer.")
                    .font(.callout).foregroundStyle(.orange)
            }
            if let error = voice.driverError ?? voice.sampleError { Text(error).font(.callout).foregroundStyle(.red) }
        }
        .onDisappear { voice.stopSample() }
    }

    @ViewBuilder private var status: some View {
        HStack(spacing: 10) {
            switch voice.status {
            case .off: dot(.gray, "Off")
            case .starting: dot(.yellow, "Starting…")
            case .live:
                dot(.green, "Live. Pick “\(MicDriver.name)” in your app")
                TimelineView(.animation(minimumInterval: 1.0 / 20)) { _ in
                    Capsule().fill(.primary.opacity(0.12)).frame(width: 46, height: 6).overlay(alignment: .leading) {
                        Capsule().fill(.green).frame(width: 46 * CGFloat(min(1, voice.level.value)))
                    }
                }
                .accessibilityHidden(true)
            case .noDriver:
                dot(.orange, "Add Soundz Mic so apps can use it")
                Button(voice.installing ? "Adding…" : "Add Soundz Mic") { voice.installDriver() }
                    .buttonStyle(.glassProminent).disabled(voice.installing)
                    .help("Asks for your password. Sound cuts out for a moment.")
            case .noPermission:
                dot(.orange, "Microphone access is off")
                Button("Open Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                }.buttonStyle(.glass)
            case .failed(let message): dot(.red, message)
            }
        }
    }

    private func dot(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 10) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(text).fontWeight(.medium).foregroundStyle(.primary.opacity(0.72)).lineLimit(2)
        }
    }

    @ViewBuilder private var sampleControls: some View {
        switch voice.sample {
        case .recording:
            TimelineView(.animation(minimumInterval: 1.0 / 20)) { _ in
                ProgressView(value: voice.recordProgress) { Text("Say something…").font(.callout) }.frame(width: 150)
            }
            Button("Cancel") { voice.stopSample() }.buttonStyle(.glass)
        case .playing:
            Button("Stop", systemImage: "stop.fill") { voice.stopSample() }.buttonStyle(.glassProminent)
        case .none, .ready:
            if voice.sample == .ready { Button("Play", systemImage: "play.fill") { voice.play() }.buttonStyle(.glass) }
            Button("Record and hear myself", systemImage: "mic.fill") { voice.record() }.buttonStyle(.glassProminent)
        }
    }
}

private struct VoiceChart: View {
    @Environment(VoiceModel.self) private var voice
    private static let range = VoiceBands.maxGain + 2

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { geo in
                let size = geo.size
                let points = voice.profile.gains.enumerated().map { i, g in
                    CGPoint(x: size.width * (CGFloat(i) + 0.5) / CGFloat(VoiceBands.count),
                            y: size.height * CGFloat(0.5 - g / (2 * Self.range)))
                }
                ZStack {
                    Path { $0.move(to: .init(x: points[0].x, y: size.height / 2)); $0.addLine(to: .init(x: points[7].x, y: size.height / 2)) }
                        .stroke(.primary.opacity(0.18), style: .init(lineWidth: 1, dash: [4, 5]))
                    smoothArea(points, to: size.height / 2).fill(.purple.opacity(0.22))
                    smoothCurve(points).stroke(.purple, style: .init(lineWidth: 3, lineCap: .round))
                    ForEach(0..<VoiceBands.count, id: \.self) { i in
                        let gain = voice.profile.gains[i]
                        BandHandle(position: points[i], color: .purple, text: String(format: "%+.0f dB", gain),
                                   label: "\(VoiceBands.names[i]), \(VoiceBands.labels[i]) hertz") { y in
                            set(i, (0.5 - Float(y / size.height)) * 2 * Self.range)
                        } step: { set(i, gain + $0) }
                    }
                }
                .coordinateSpace(.named("chart"))
            }
            HStack(spacing: 0) {
                ForEach(0..<VoiceBands.count, id: \.self) { i in
                    VStack(spacing: 1) {
                        Text(VoiceBands.names[i]).font(.callout.weight(.medium))
                        Text(VoiceBands.labels[i]).font(.caption).foregroundStyle(.primary.opacity(0.72))
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .accessibilityHidden(true)
        }
        .card()
    }

    private func set(_ i: Int, _ gain: Float) {
        let g = max(-VoiceBands.maxGain, min(VoiceBands.maxGain, gain))
        voice.profile.gains[i] = abs(g) < 0.5 ? 0 : g       // snaps to "unchanged"
    }
}
