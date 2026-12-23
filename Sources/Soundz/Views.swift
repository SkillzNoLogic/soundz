import SwiftUI

struct RootView: View {
    enum Tab: String { case hear, voice }
    @Environment(Model.self) private var model
    @AppStorage("tab") private var tab = Tab.hear

    var body: some View {
        ZStack {
            switch model.screen {
            case .intro: IntroView()
            case .testing: TestView()
            case .main:
                switch tab {
                case .hear: MainView()
                case .voice: VoiceView()
                }
            }
        }
        .padding(.horizontal, 28).padding(.bottom, 26).padding(.top, 44)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            if model.screen == .main {
                Picker("Section", selection: $tab) {
                    Text("What I hear").tag(Tab.hear)
                    Text("My voice").tag(Tab.voice)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().padding(.top, 10)
            }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        .ignoresSafeArea()                       // glass fills the title bar area too
        .frame(width: 660, height: 560)
        .gesture(WindowDragGesture())
        .background(ClearWindow())
        .animation(.smooth(duration: 0.35), value: model.screen)
    }
}

/// Makes the window itself transparent so the glass is the window.
private struct ClearWindow: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            window?.isOpaque = false
            window?.backgroundColor = .clear
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}

extension View {
    func card() -> some View {
        padding(18).background(.primary.opacity(0.06), in: .rect(cornerRadius: 18))
    }
}

// MARK: - Setup

private struct IntroView: View {
    @Environment(Model.self) private var model

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "waveform.path.ecg").font(.system(size: 46, weight: .medium)).foregroundStyle(.blue)
            Text("Set up Dynamic Sound").font(.title.bold())
            Text("You'll hear 8 tones that start quiet and slowly get louder. Press **Too loud** the moment one becomes uncomfortable. That becomes the maximum volume for that frequency.")
                .multilineTextAlignment(.center).foregroundStyle(.primary.opacity(0.72)).frame(maxWidth: 460)
            VStack(alignment: .leading, spacing: 12) {
                Label("Set your volume to a normal listening level first", systemImage: "speaker.wave.2.fill")
                Label("Pause anything that's playing", systemImage: "pause.circle")
                Label("Takes about a minute", systemImage: "clock")
                Label("Use the speakers or headphones you use most", systemImage: "headphones")
            }
            .card()
            if let error = model.testError { Text(error).foregroundStyle(.red).font(.callout) }
            Spacer(minLength: 0)
            Button { model.startTest() } label: { Text("Start").frame(maxWidth: 320) }
                .buttonStyle(.glassProminent).keyboardShortcut(.defaultAction)
            Button { model.screen = .main } label: { Text("Set up later").frame(maxWidth: 320) }
                .buttonStyle(.glass)
        }
        .controlSize(.extraLarge)
    }
}

private struct TestView: View {
    @Environment(Model.self) private var model

    var body: some View {
        let progress = Double((model.toneDB - Model.startDB) / (TonePlayer.maxDB - Model.startDB))
        VStack(spacing: 24) {
            HStack(spacing: 8) {
                ForEach(0..<Bands.count, id: \.self) { i in
                    Capsule().fill(i < model.position ? Color.blue : .primary.opacity(i == model.position ? 0.4 : 0.12))
                        .frame(height: 5)
                }
            }
            .accessibilityElement().accessibilityLabel("Tone \(min(model.position + 1, Bands.count)) of \(Bands.count)")
            Spacer()
            ZStack {
                Arc(fraction: progress, color: .orange, width: 14).frame(width: 230, height: 230)
                VStack(spacing: 4) {
                    Text(model.testBand.map { Bands.labels[$0] + " Hz" } ?? "").font(.system(size: 40, weight: .bold))
                    Text("Getting louder…").foregroundStyle(.primary.opacity(0.72))
                }
            }
            Spacer()
            Button { model.tooLoud() } label: { Text("Too loud").frame(maxWidth: 320) }
                .buttonStyle(.glassProminent).tint(.orange).keyboardShortcut(.space, modifiers: [])
            Button("Cancel") { model.cancelTest() }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
            Text("Or press Space. If a tone never bothers you, just let it finish.").font(.callout).foregroundStyle(.primary.opacity(0.72))
        }
        .controlSize(.extraLarge)
    }
}

// MARK: - Main

private struct MainView: View {
    @Environment(Model.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 18) {
            HStack {
                StatusLabel()
                Spacer()
                Toggle("Leveller", isOn: $model.profile.leveller).toggleStyle(.button).buttonStyle(.glass)
                    .help("Evens out quiet and loud passages")
                Toggle("Dynamic Sound", isOn: $model.profile.enabled).toggleStyle(.switch).labelsHidden()
            }
            // Pauses by itself when the window is hidden.
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                VStack(spacing: 10) {
                    CeilingChart(levels: model.shared.levels.map(\.value), tick: context.date)
                    Text("Drag a dot to set that frequency's maximum. Click a label to hear it.")
                        .font(.callout).foregroundStyle(.primary.opacity(0.72))
                    Gauges(shared: model.shared, tick: context.date)
                }
            }
            HStack {
                OutputPicker()
                Spacer()
                Button("Test again") { model.startTest() }.buttonStyle(.glass)
                Button("Reset", role: .destructive) { model.reset() }.buttonStyle(.glass)
            }
        }
    }
}

/// Chooses the Mac's output device; Soundz always follows it.
struct OutputPicker: View {
    @Environment(Model.self) private var model

    var body: some View {
        Picker("Output", selection: .init(get: { model.output }, set: { model.choose(output: $0) })) {
            ForEach(model.outputs) { Text($0.name).tag($0.id) }
        }
        .frame(maxWidth: 290)
    }
}

private struct StatusLabel: View {
    @Environment(Model.self) private var model

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let (text, color) = describe()
            HStack(spacing: 10) {
                Circle().fill(color).frame(width: 9, height: 9)
                Text(text).fontWeight(.medium).foregroundStyle(.primary.opacity(0.72)).lineLimit(2)
                if model.status == .noAudio {
                    Button("Open Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
                    }.buttonStyle(.glass)
                }
            }
        }
    }

    private func describe() -> (String, Color) {
        switch model.status {
        case .off: ("Off", .gray)
        case .starting: ("Starting…", .yellow)
        case .waiting: ("Ready, waiting for something to play", .yellow)
        case .noAudio: ("Hearing nothing. Is audio recording allowed?", .orange)
        case .conflict: ("Paused: quit Soundly to use Soundz", .orange)
        case .failed(let message): (message, .red)
        case .running:
            if model.shared.reduction.value > 0.5 { ("Easing loud sound down", .green) }
            else { ("Listening", .green) }
        }
    }
}

private struct CeilingChart: View {
    @Environment(Model.self) private var model
    let levels: [Float]
    let tick: Date
    private static let floor: Float = -70

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { geo in
                let size = geo.size
                let caps = model.profile.ceilings.enumerated().map { point($0.offset, $0.element, size) }
                let live = levels.enumerated().map { point($0.offset, $0.element, size) }
                ZStack {
                    ForEach([-20, -40, -60] as [Float], id: \.self) { db in
                        let y = point(0, db, size).y
                        Path { $0.move(to: .init(x: caps[0].x, y: y)); $0.addLine(to: .init(x: caps[7].x, y: y)) }
                            .stroke(.primary.opacity(0.1), style: .init(lineWidth: 1, dash: [4, 5]))
                    }
                    smoothArea(caps, to: 0).fill(.orange.opacity(0.16))
                    smoothArea(live, to: size.height)
                        .fill(.linearGradient(colors: [.blue.opacity(0.4), .blue.opacity(0.03)], startPoint: .top, endPoint: .bottom))
                    smoothCurve(live).stroke(.blue, style: .init(lineWidth: 3, lineCap: .round))
                    smoothCurve(caps).stroke(.orange, style: .init(lineWidth: 2, lineCap: .round, dash: [7, 5]))
                    ForEach(0..<Bands.count, id: \.self) { i in
                        let value = model.profile.ceilings[i]
                        BandHandle(position: caps[i], color: .orange, text: value >= 0 ? "No limit" : "\(Int(value.rounded())) dB",
                                   label: "\(Bands.labels[i]) hertz maximum") { y in
                            set(i, Float(y / size.height) * Self.floor)
                        } step: { set(i, value + 2 * $0) }
                    }
                }
                .coordinateSpace(.named("chart"))
            }
            HStack(spacing: 0) {
                ForEach(0..<Bands.count, id: \.self) { i in
                    Button(Bands.labels[i]) { model.preview(i) }
                        .buttonStyle(.plain).font(.callout.weight(.medium)).foregroundStyle(.primary.opacity(0.72))
                        .frame(maxWidth: .infinity).contentShape(.rect)
                        .help("Play \(Bands.labels[i]) Hz at its maximum")
                }
            }
        }
        .card()
    }

    private func set(_ i: Int, _ db: Float) { model.profile.ceilings[i] = min(0, max(-60, db)) }

    /// Bands are evenly spaced and centred over their labels.
    private func point(_ i: Int, _ db: Float, _ size: CGSize) -> CGPoint {
        CGPoint(x: size.width * (CGFloat(i) + 0.5) / CGFloat(Bands.count),
                y: size.height * CGFloat(min(1, max(0, db / Self.floor))))
    }
}

/// A curve through evenly spaced points that never overshoots them.
func smoothCurve(_ p: [CGPoint]) -> Path {
    Path { path in
        path.move(to: p[0])
        for (a, b) in zip(p, p.dropFirst()) {
            let mid = (a.x + b.x) / 2
            path.addCurve(to: b, control1: .init(x: mid, y: a.y), control2: .init(x: mid, y: b.y))
        }
    }
}

func smoothArea(_ p: [CGPoint], to y: CGFloat) -> Path {
    var path = smoothCurve(p)
    path.addLine(to: .init(x: p[p.count - 1].x, y: y))
    path.addLine(to: .init(x: p[0].x, y: y))
    path.closeSubpath()
    return path
}

/// A dot you drag up and down. Expects a "chart" coordinate space around it.
struct BandHandle: View {
    let position: CGPoint, color: Color, text: String, label: String
    let drag: (CGFloat) -> Void
    let step: (Float) -> Void
    @State private var dragging = false

    var body: some View {
        Circle().fill(.white).stroke(color, lineWidth: 3).frame(width: 15, height: 15)
            .scaleEffect(dragging ? 1.3 : 1)
            .frame(width: 40, height: 40).contentShape(.circle)
            .overlay(alignment: .top) {
                if dragging {
                    Text(text).font(.caption.bold()).monospacedDigit().fixedSize()
                        .padding(.horizontal, 8).padding(.vertical, 3).background(.white, in: .capsule).foregroundStyle(.black)
                        .offset(y: position.y < 40 ? 38 : -18)
                }
            }
            .position(position)
            .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("chart"))
                .onChanged { dragging = true; drag($0.location.y) }
                .onEnded { _ in dragging = false })
            .accessibilityElement().accessibilityLabel(label).accessibilityValue(text)
            .accessibilityAdjustableAction { step($0 == .increment ? 1 : -1) }
    }
}

private struct Gauges: View {
    let shared: SharedState
    let tick: Date

    var body: some View {
        let cut = shared.reduction.value, level = shared.levellerGain.value, loud = shared.loudness.value
        HStack {
            gauge("Softening", cut < 0.05 ? "0 dB" : String(format: "−%.1f dB", cut), cut / 24, .orange)
            gauge("Leveller", String(format: "%+.1f dB", level), abs(level) / 9, .cyan)
            gauge("Loudness", loud <= -80 ? "–" : String(format: "%.0f dB", loud), (loud + 70) / 70, .blue)
        }
    }

    private func gauge(_ title: String, _ value: String, _ fraction: Float, _ color: Color) -> some View {
        ZStack {
            Arc(fraction: Double(fraction), color: color, width: 8).frame(width: 112, height: 112)
            VStack(spacing: 1) {
                Text(value).font(.headline).monospacedDigit()
                Text(title).font(.caption).foregroundStyle(.primary.opacity(0.72))
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

private struct Arc: View {
    let fraction: Double, color: Color, width: CGFloat

    var body: some View {
        let style = StrokeStyle(lineWidth: width, lineCap: .round)
        ZStack {
            Circle().trim(from: 0, to: 0.75).stroke(.primary.opacity(0.1), style: style)
            Circle().trim(from: 0, to: 0.75 * min(1, max(0.001, fraction))).stroke(color, style: style)
        }
        .rotationEffect(.degrees(135))
        .padding(width / 2)
    }
}
