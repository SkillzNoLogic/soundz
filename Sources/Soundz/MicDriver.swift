import CoreAudio
import Foundation

/// The bundled "Soundz Mic" virtual microphone.
enum MicDriver {
    static let name = "Soundz Mic"
    private static let feedUID = "SoundzMicFeed"
    private static let installed = "/Library/Audio/Plug-Ins/HAL/SoundzMic.driver"

    /// Hidden device that feeds the mic. Hidden devices aren't listed, so it is looked up by ID.
    static func feed() -> AudioObjectID? {
        var addr = HAL.address(kAudioHardwarePropertyTranslateUIDToDevice)
        var uid = feedUID as CFString, id = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(HAL.system, &addr, UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
        }
        return status == noErr && id != 0 ? id : nil
    }

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: installed) }

    /// macOS shows its own password prompt; Soundz never sees the password. Restarting coreaudiod makes the
    /// change take effect without a reboot and interrupts sound for a moment.
    static func install() async throws {
        guard let source = Bundle.main.url(forResource: "SoundzMic", withExtension: "driver") else {
            throw DriverError(message: "The mic driver is missing from this copy of Soundz")
        }
        try await asAdmin("""
            set src to quoted form of (item 1 of argv)
            set dst to quoted form of (item 2 of argv)
            do shell script "mkdir -p /Library/Audio/Plug-Ins/HAL && rm -rf " & dst & " && cp -RX " & src & " " & dst & \
            " && chown -R root:wheel " & dst & " && chmod -R go-w " & dst & " && killall coreaudiod" \
            with prompt "Soundz wants to add a virtual microphone." with administrator privileges
            """, [source.path, installed])
    }

    static func remove() async throws {
        try await asAdmin("""
            set dst to quoted form of (item 1 of argv)
            do shell script "rm -rf " & dst & " && killall coreaudiod" \
            with prompt "Soundz wants to remove its virtual microphone." with administrator privileges
            """, [installed])
    }

    struct DriverError: LocalizedError { let message: String; var errorDescription: String? { message } }

    private static func asAdmin(_ body: String, _ arguments: [String]) async throws {
        let script = "on run argv\n\(body)\nend run"
        try await Task.detached {
            let process = Process(), errors = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script] + arguments
            process.standardError = errors
            try process.run()
            let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            if process.terminationStatus != 0 {
                if text.contains("-128") { throw CancellationError() }      // pressed Cancel
                throw DriverError(message: text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }.value
    }
}
