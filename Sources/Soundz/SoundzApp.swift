import SwiftUI

@main struct SoundzApp: App {
    @State private var model = Model()

    var body: some Scene {
        Window("Soundz", id: "main") {
            RootView().environment(model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)

        // Keeps the app reachable (and processing) after the window is closed.
        MenuBarExtra("Soundz", systemImage: "waveform.path.ecg") { MenuContent().environment(model) }
    }
}

private struct MenuContent: View {
    @Environment(Model.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        Toggle("Dynamic Sound", isOn: $model.profile.enabled)
        Button("Open Soundz") { openWindow(id: "main"); NSApp.activate() }
        Divider()
        Button("Quit Soundz") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
