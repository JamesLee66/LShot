import Foundation
import Combine
import CoreGraphics
import ApplicationServices
import AVFoundation
import AppKit
import LShotCore

/// Tracks and requests macOS TCC permissions strictly on-device (Screen Recording, Accessibility, Input Monitoring, Mic, Camera).
@MainActor
public final class PermissionCoordinator: ObservableObject {
    public static let shared = PermissionCoordinator()

    @Published public private(set) var hasScreenRecording: Bool = false
    @Published public private(set) var hasAccessibility: Bool = false
    @Published public private(set) var hasInputMonitoring: Bool = false
    @Published public private(set) var hasMicrophone: Bool = false
    @Published public private(set) var hasCamera: Bool = false

    private var liveVerifiedScreenRecording: Bool = false

    public var snapshot: OnboardingPermissionSnapshot {
        OnboardingPermissionSnapshot(
            screenRecording: hasScreenRecording,
            accessibility: hasAccessibility,
            inputMonitoring: hasInputMonitoring,
            microphone: hasMicrophone,
            camera: hasCamera
        )
    }

    public init() {
        refreshStatuses()
    }

    public func refreshStatuses() {
        hasScreenRecording = CGPreflightScreenCaptureAccess() || liveVerifiedScreenRecording
        hasAccessibility = AXIsProcessTrusted()
        hasInputMonitoring = CGPreflightListenEventAccess()
        hasMicrophone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        hasCamera = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    }

    public func markScreenRecordingVerified() {
        liveVerifiedScreenRecording = true
        hasScreenRecording = true
    }

    @discardableResult
    public func requestScreenRecording() -> Bool {
        let granted = CGRequestScreenCaptureAccess()
        hasScreenRecording = granted || CGPreflightScreenCaptureAccess() || liveVerifiedScreenRecording
        if !hasScreenRecording {
            ScreenRecordingGrantMonitor.shared.start()
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
        return hasScreenRecording
    }

    @discardableResult
    public func requestAccessibility() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        hasAccessibility = trusted
        if !trusted,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        return trusted
    }

    @discardableResult
    public func requestInputMonitoring() -> Bool {
        if CGPreflightListenEventAccess() {
            hasInputMonitoring = true
            return true
        }
        let ok = CGRequestListenEventAccess()
        hasInputMonitoring = ok || CGPreflightListenEventAccess()
        if !hasInputMonitoring,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
        return hasInputMonitoring
    }

    public func requestMicrophone() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .authorized {
            hasMicrophone = true
            return true
        }
        if status == .notDetermined {
            let ok = await AVCaptureDevice.requestAccess(for: .audio)
            hasMicrophone = ok
            return ok
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
        return false
    }

    public func requestCamera() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .authorized {
            hasCamera = true
            return true
        }
        if status == .notDetermined {
            let ok = await AVCaptureDevice.requestAccess(for: .video)
            hasCamera = ok
            return ok
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
        return false
    }
}
