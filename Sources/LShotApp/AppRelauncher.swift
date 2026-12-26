import Foundation
import AppKit

/// Handles silent automatic relaunch when macOS requires a fresh process to apply
/// a newly granted Screen & System Audio Recording TCC bit.
enum AppRelauncher {
    static let openSettingsGeneralKey = "com.lshot.postRelaunch.openSettingsGeneral"

    @MainActor
    static func relaunchOpeningSettingsGeneral() {
        UserDefaults.standard.set(true, forKey: openSettingsGeneralKey)
        UserDefaults.standard.synchronize()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "sleep 0.8; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? proc.run()

        NSApp.terminate(nil)
    }
}
