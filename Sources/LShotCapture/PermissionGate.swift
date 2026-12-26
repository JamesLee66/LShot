import Foundation
import ApplicationServices
import AVFoundation
import AppKit
import LShotCore

public enum OnDemandPermission: Hashable, Sendable {
    case accessibility
    case microphone
    case camera
}

/// On-demand permission requester for non-blocking optional features (Accessibility, Microphone, Camera).
/// First use triggers the native macOS prompt; if previously denied, shows a guided LShot alert with
/// "Open System Settings" and supports live grant polling so the feature resumes automatically without restart.
@MainActor
public enum PermissionGate {
    private static var activeWaiters: [OnDemandPermission: Timer] = [:]
    private static let askedAccessibilityKey = "com.lshot.perm.asked.accessibility"

    public static func isGranted(_ permission: OnDemandPermission) -> Bool {
        switch permission {
        case .accessibility:
            return AXIsProcessTrusted()
        case .microphone:
            return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .camera:
            return AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        }
    }

    public static func ensure(_ permission: OnDemandPermission) async -> Bool {
        switch permission {
        case .accessibility:
            if AXIsProcessTrusted() {
                PermissionCoordinator.shared.refreshStatuses()
                return true
            }
            if !UserDefaults.standard.bool(forKey: askedAccessibilityKey) {
                UserDefaults.standard.set(true, forKey: askedAccessibilityKey)
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                let trusted = AXIsProcessTrustedWithOptions(options)
                PermissionCoordinator.shared.refreshStatuses()
                return trusted
            }
            presentDeniedAlert(.accessibility)
            PermissionCoordinator.shared.refreshStatuses()
            return false

        case .microphone, .camera:
            let mediaType: AVMediaType = (permission == .microphone) ? .audio : .video
            let status = AVCaptureDevice.authorizationStatus(for: mediaType)
            switch status {
            case .authorized:
                PermissionCoordinator.shared.refreshStatuses()
                return true
            case .notDetermined:
                let ok = await AVCaptureDevice.requestAccess(for: mediaType)
                PermissionCoordinator.shared.refreshStatuses()
                return ok
            case .denied, .restricted:
                presentDeniedAlert(permission)
                PermissionCoordinator.shared.refreshStatuses()
                return false
            @unknown default:
                PermissionCoordinator.shared.refreshStatuses()
                return false
            }
        }
    }

    public static func waitForGrant(
        _ permission: OnDemandPermission,
        timeout: TimeInterval = 180,
        onGranted: @escaping @MainActor () -> Void
    ) {
        activeWaiters[permission]?.invalidate()
        activeWaiters.removeValue(forKey: permission)

        if isGranted(permission) {
            PermissionCoordinator.shared.refreshStatuses()
            onGranted()
            return
        }

        let started = Date()
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { t in
            Task { @MainActor in
                if isGranted(permission) {
                    t.invalidate()
                    activeWaiters.removeValue(forKey: permission)
                    PermissionCoordinator.shared.refreshStatuses()
                    onGranted()
                } else if Date().timeIntervalSince(started) >= timeout {
                    t.invalidate()
                    activeWaiters.removeValue(forKey: permission)
                }
            }
        }
        activeWaiters[permission] = timer
    }

    private static func presentDeniedAlert(_ permission: OnDemandPermission) {
        let l10n = LocalizationManager.shared
        let titleKey: L10nKey
        let settingsURLString: String
        switch permission {
        case .accessibility:
            titleKey = .permAccessibilityTitle
            settingsURLString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .microphone:
            titleKey = .permMicrophoneTitle
            settingsURLString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .camera:
            titleKey = .permCameraTitle
            settingsURLString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
        }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = l10n.tr(.permDeniedAlertTitleFormat, l10n.tr(titleKey))
        alert.informativeText = l10n.tr(.permDeniedAlertBody)
        alert.addButton(withTitle: l10n.tr(.permOpenSystemSettings))
        alert.addButton(withTitle: l10n.tr(.actionCancel))
        alert.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 5)

        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: settingsURLString) {
            NSWorkspace.shared.open(url)
        }
    }
}
