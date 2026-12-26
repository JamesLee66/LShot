import Foundation
import CoreGraphics
import ScreenCaptureKit
import LShotCore

/// Polls Screen & System Audio Recording permission via an isolated child-process probe
/// (`lshot-cli --probe-screen-capture-access`) to bypass macOS's in-process TCC cache.
/// Once granted, performs a silent ScreenCaptureKit self-check: if live capture already succeeds,
/// marks permission verified without restarting; otherwise invokes `onRequiresRelaunch`.
@MainActor
public final class ScreenRecordingGrantMonitor {
    public static let shared = ScreenRecordingGrantMonitor()

    public var onVerifiedGrant: (() -> Void)?
    public var onRequiresRelaunch: (() -> Void)?

    private var timer: Timer?
    private var startedAt: Date = .distantPast
    private var probing: Bool = false

    private init() {}

    public func start() {
        if PermissionCoordinator.shared.hasScreenRecording { return }
        if timer != nil { return }
        startedAt = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.tick()
            }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() async {
        if PermissionCoordinator.shared.hasScreenRecording {
            stop()
            return
        }
        if Date().timeIntervalSince(startedAt) >= 15 * 60 {
            stop()
            return
        }
        guard !probing else { return }
        probing = true
        defer { probing = false }

        let granted = await Self.probe()
        if granted {
            stop()
            await verifyAndApply()
        }
    }

    private func verifyAndApply() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard !content.displays.isEmpty else {
                onRequiresRelaunch?()
                return
            }
            PermissionCoordinator.shared.markScreenRecordingVerified()
            onVerifiedGrant?()
        } catch {
            onRequiresRelaunch?()
        }
    }

    nonisolated static func probe() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let cliURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/lshot-cli")
                guard FileManager.default.isExecutableFile(atPath: cliURL.path) else {
                    continuation.resume(returning: CGPreflightScreenCaptureAccess())
                    return
                }
                let proc = Process()
                proc.executableURL = cliURL
                proc.arguments = ["--probe-screen-capture-access"]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    continuation.resume(returning: proc.terminationStatus == 0)
                } catch {
                    continuation.resume(returning: CGPreflightScreenCaptureAccess())
                }
            }
        }
    }
}
