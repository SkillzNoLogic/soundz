import SwiftUI

@main struct SoundzApp: App {
    @State private var model = Model()
    @State private var voice = VoiceModel()

    var body: some Scene {
        Window("Soundz", id: "main") {
            RootView().environment(model).environment(voice)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)

        // Keeps the app reachable (and processing) after the window is closed.
        MenuBarExtra("Soundz", systemImage: "waveform.path.ecg") { MenuContent().environment(model).environment(voice) }
    }
}

private struct MenuContent: View {
    @Environment(Model.self) private var model
    @Environment(VoiceModel.self) private var voice
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        @Bindable var voice = voice
        Toggle("Dynamic Sound", isOn: $model.profile.enabled)
        Toggle("Use My Changed Voice", isOn: $voice.enabled)
        Button("Open Soundz") { openWindow(id: "main"); NSApp.activate() }
        if voice.driverInstalled { Button("Remove Soundz Mic…") { voice.removeDriver() }.disabled(voice.installing) }
        Divider()
        Button("Quit Soundz") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
