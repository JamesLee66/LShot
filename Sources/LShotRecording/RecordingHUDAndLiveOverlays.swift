import Foundation
import Combine
import AppKit
import SwiftUI
import AVFoundation
import ApplicationServices
import LShotCore
import LShotCapture

/// Pre-recording Setup HUD + Active Recording Floating Control Bar, Webcam Mirror Bubble,
/// Keystroke Toast Pill, and Fading Live Screen Annotation Pen.
@MainActor
public final class RecordingHUDCoordinator: ObservableObject {
    public static let shared = RecordingHUDCoordinator()

    @Published public var recordSystemAudio: Bool = AppSettings.shared.recordSystemAudioByDefault
    @Published public var selectedMicID: String = ""
    @Published public var selectedCameraID: String = ""
    @Published public var highlightClicks: Bool = AppSettings.shared.recordClicksByDefault
    @Published public var showKeystrokes: Bool = AppSettings.shared.recordKeystrokesByDefault
    @Published public var frameRate: Int = AppSettings.shared.recordingFrameRate
    @Published public var preferGIF: Bool = false

    private var pendingTarget: RecordingTargetSpec = .fullscreen(displayID: nil)
    private var setupPanel: NSPanel?
    private var activeControlPanel: NSPanel?
    private var regionBoundaryWindow: NSWindow?
    private var webcamPreviewPanel: NSPanel?
    private var liveDrawWindow: NSWindow?
    private var keystrokeObserver: AnyCancellable?

    public init() {}

    public func presentSetupHUD(target: RecordingTargetSpec, preferGIF: Bool = false) {
        self.pendingTarget = target
        self.preferGIF = preferGIF

        let screen = NSScreen.main ?? NSScreen.screens.first!
        let w: CGFloat = 680
        let h: CGFloat = 78
        let rect = CGRect(x: screen.visibleFrame.midX - w * 0.5, y: screen.visibleFrame.minY + 64, width: w, height: h)

        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: RecordingSetupBarView(
            coordinator: self,
            onStart: { [weak self] in self?.launchRecordingNow() },
            onCancel: { [weak self] in self?.dismissSetupHUD() }
        ))
        panel.orderFrontRegardless()
        self.setupPanel = panel

        if showKeystrokes && !AXIsProcessTrusted() {
            handleKeystrokeToggle(true)
        }
    }

    public func handleMicSelection(_ id: String) {
        guard !id.isEmpty else { return }
        Task { @MainActor [weak self] in
            if await PermissionGate.ensure(.microphone) { return }
            guard let self else { return }
            if self.selectedMicID == id {
                self.selectedMicID = ""
            }
            PermissionGate.waitForGrant(.microphone) { [weak self] in
                self?.selectedMicID = id
            }
        }
    }

    public func handleCameraSelection(_ id: String) {
        guard !id.isEmpty else { return }
        Task { @MainActor [weak self] in
            if await PermissionGate.ensure(.camera) { return }
            guard let self else { return }
            if self.selectedCameraID == id {
                self.selectedCameraID = ""
            }
            PermissionGate.waitForGrant(.camera) { [weak self] in
                self?.selectedCameraID = id
            }
        }
    }

    public func handleKeystrokeToggle(_ enabled: Bool) {
        guard enabled else { return }
        Task { @MainActor [weak self] in
            if await PermissionGate.ensure(.accessibility) { return }
            guard let self else { return }
            if self.showKeystrokes {
                self.showKeystrokes = false
            }
            PermissionGate.waitForGrant(.accessibility) { [weak self] in
                self?.showKeystrokes = true
            }
        }
    }

    public func dismissSetupHUD() {
        setupPanel?.orderOut(nil)
        setupPanel = nil
    }

    private func launchRecordingNow() {
        dismissSetupHUD()
        presentActiveControlBar()
        if case let .area(cocoaRect) = pendingTarget {
            presentNonCapturedRegionBoundary(around: cocoaRect)
        }
        if !selectedCameraID.isEmpty {
            presentWebcamLiveMirror(deviceID: selectedCameraID)
        }
        presentLiveDrawingCanvas()

        var excludedWinIDs: [Int] = []
        if let ctrl = activeControlPanel { excludedWinIDs.append(ctrl.windowNumber) }
        if let boundary = regionBoundaryWindow { excludedWinIDs.append(boundary.windowNumber) }
        if let cam = webcamPreviewPanel { excludedWinIDs.append(cam.windowNumber) }
        if let draw = liveDrawWindow { excludedWinIDs.append(draw.windowNumber) }

        let cfg = RecordingSessionConfig(
            target: pendingTarget,
            preferGIFOutput: preferGIF,
            frameRate: frameRate,
            recordSystemAudio: recordSystemAudio,
            microphoneDeviceID: selectedMicID.isEmpty ? nil : selectedMicID,
            webcamDeviceID: selectedCameraID.isEmpty ? nil : selectedCameraID,
            highlightClicks: highlightClicks,
            showKeystrokes: showKeystrokes
        )

        MultiTrackScreenRecorder.shared.onLivePenToggled = { [weak self] enabled in
            self?.liveDrawWindow?.ignoresMouseEvents = !enabled
        }

        Task { @MainActor in
            do {
                try await MultiTrackScreenRecorder.shared.startRecording(
                    config: cfg,
                    excludedWindowNumbers: excludedWinIDs
                )
            } catch {
                teardownActiveRecordingOverlays()
            }
        }
    }

    public func stopRecordingFromBar() {
        Task { @MainActor in
            await MultiTrackScreenRecorder.shared.stopAndFinalize()
            teardownActiveRecordingOverlays()
        }
    }

    public func cancelRecordingFromBar() {
        Task { @MainActor in
            await MultiTrackScreenRecorder.shared.cancelAndDiscard()
            teardownActiveRecordingOverlays()
        }
    }

    private func presentActiveControlBar() {
        let screen = NSScreen.main ?? NSScreen.screens.first!
        let w: CGFloat = 390
        let h: CGFloat = 48
        let rect = CGRect(x: screen.visibleFrame.midX - w * 0.5, y: screen.visibleFrame.maxY - h - 14, width: w, height: h)

        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: ActiveRecordingBarView(
            recorder: MultiTrackScreenRecorder.shared,
            onStop: { [weak self] in self?.stopRecordingFromBar() },
            onCancel: { [weak self] in self?.cancelRecordingFromBar() }
        ))
        panel.orderFrontRegardless()
        self.activeControlPanel = panel
    }

    private func presentWebcamLiveMirror(deviceID: String) {
        let screen = NSScreen.main ?? NSScreen.screens.first!
        let size: CGFloat = 168
        let rect = CGRect(x: screen.visibleFrame.maxX - size - 28, y: screen.visibleFrame.minY + 28, width: size, height: size)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = WebcamPreviewLayerView(deviceID: deviceID, frame: CGRect(origin: .zero, size: CGSize(width: size, height: size)))
        panel.orderFrontRegardless()
        self.webcamPreviewPanel = panel
    }

    private func presentLiveDrawingCanvas() {
        let screen = NSScreen.main ?? NSScreen.screens.first!
        let win = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.level = .floating
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.contentView = FadingScreenPenView(frame: CGRect(origin: .zero, size: screen.frame.size))
        win.orderFrontRegardless()
        self.liveDrawWindow = win
    }

    private func presentNonCapturedRegionBoundary(around cocoaRect: CGRect) {
        let frameRect = cocoaRect.insetBy(dx: -4, dy: -4)
        let win = NSWindow(contentRect: frameRect, styleMask: [.borderless], backing: .buffered, defer: false)
        win.level = .statusBar
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.contentView = RecordingRegionBoundaryView(frame: CGRect(origin: .zero, size: frameRect.size))
        win.orderFrontRegardless()
        self.regionBoundaryWindow = win
    }

    private func teardownActiveRecordingOverlays() {
        activeControlPanel?.orderOut(nil)
        activeControlPanel = nil
        regionBoundaryWindow?.orderOut(nil)
        regionBoundaryWindow = nil
        webcamPreviewPanel?.orderOut(nil)
        webcamPreviewPanel = nil
        liveDrawWindow?.orderOut(nil)
        liveDrawWindow = nil
    }
}

// MARK: - SwiftUI Setup & Active Recording Bars

private struct RecordingSetupBarView: View {
    @ObservedObject var coordinator: RecordingHUDCoordinator
    let onStart: () -> Void
    let onCancel: () -> Void
    @ObservedObject private var l10n = LocalizationManager.shared

    var body: some View {
        let _ = l10n.revision
        let mics = MultiTrackScreenRecorder.availableMicrophones()
        let cams = MultiTrackScreenRecorder.availableCameras()

        HStack(spacing: 10) {
            Toggle(isOn: $coordinator.recordSystemAudio) {
                Label(l10n.tr(.recSystemAudio), systemImage: coordinator.recordSystemAudio ? "speaker.wave.2.fill" : "speaker.slash")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .toggleStyle(.button)

            Picker("", selection: $coordinator.selectedMicID) {
                Text(l10n.tr(.recNoMicrophone)).tag("")
                ForEach(mics, id: \.uniqueID) { mic in
                    Text(mic.localizedName).tag(mic.uniqueID)
                }
            }
            .frame(width: 120)

            Picker("", selection: $coordinator.selectedCameraID) {
                Text(l10n.tr(.recNoWebcam)).tag("")
                ForEach(cams, id: \.uniqueID) { cam in
                    Text(cam.localizedName).tag(cam.uniqueID)
                }
            }
            .frame(width: 115)

            Toggle(isOn: $coordinator.highlightClicks) {
                Image(systemName: "cursorarrow.click.2")
            }
            .toggleStyle(.button)
            .help(l10n.tr(.recShowClicks))

            Toggle(isOn: $coordinator.showKeystrokes) {
                Image(systemName: "keyboard")
            }
            .toggleStyle(.button)
            .help(l10n.tr(.recShowKeystrokes))

            Picker("", selection: $coordinator.frameRate) {
                Text("30 fps").tag(30)
                Text("60 fps").tag(60)
            }
            .frame(width: 78)

            Button(action: onStart) {
                Label(l10n.tr(.recStartButton), systemImage: "record.circle.fill")
                    .font(.system(size: 12, weight: .bold))
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)

            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
        .onReceive(coordinator.$selectedMicID.dropFirst()) { id in
            coordinator.handleMicSelection(id)
        }
        .onReceive(coordinator.$selectedCameraID.dropFirst()) { id in
            coordinator.handleCameraSelection(id)
        }
        .onReceive(coordinator.$showKeystrokes.dropFirst()) { enabled in
            coordinator.handleKeystrokeToggle(enabled)
        }
    }
}

private struct ActiveRecordingBarView: View {
    @ObservedObject var recorder: MultiTrackScreenRecorder
    let onStop: () -> Void
    let onCancel: () -> Void
    @ObservedObject private var l10n = LocalizationManager.shared

    var body: some View {
        let _ = l10n.revision
        let mins = Int(recorder.elapsedSeconds) / 60
        let secs = Int(recorder.elapsedSeconds) % 60

        HStack(spacing: 10) {
            Circle()
                .fill(recorder.isPaused ? Color.orange : Color.red)
                .frame(width: 10, height: 10)

            Text(String(format: "%02d:%02d", mins, secs))
                .font(.system(size: 13, weight: .bold, design: .monospaced))

            if let ks = recorder.latestKeystrokeLabel {
                Text(ks)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
            }

            Spacer()

            Toggle(isOn: $recorder.isLivePenEnabled) {
                Image(systemName: "pencil.tip")
            }
            .toggleStyle(.button)
            .help(l10n.tr(.recDrawPenToggle))

            Button(recorder.isPaused ? l10n.tr(.recResumeButton) : l10n.tr(.recPauseButton)) {
                recorder.togglePause()
            }
            .controlSize(.small)

            Button(l10n.tr(.recStopButton), action: onStop)
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)

            Button(action: onCancel) {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .help(l10n.tr(.actionCancel))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
    }
}

private final class WebcamPreviewLayerView: NSView {
    private let session = AVCaptureSession()

    init(deviceID: String, frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = frame.width * 0.5
        layer?.masksToBounds = true
        if let dev = AVCaptureDevice(uniqueID: deviceID),
           let inp = try? AVCaptureDeviceInput(device: dev),
           session.canAddInput(inp) {
            session.addInput(inp)
            let prev = AVCaptureVideoPreviewLayer(session: session)
            prev.videoGravity = .resizeAspectFill
            prev.frame = bounds
            layer?.addSublayer(prev)
            session.startRunning()
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        session.stopRunning()
    }
}

private final class FadingScreenPenView: NSView {
    private struct TimedStroke {
        var points: [CGPoint]
        var createdAt: CFAbsoluteTime
    }

    private var strokes: [TimedStroke] = []
    private var fadeTimer: Timer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        fadeTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pruneExpiredStrokes()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        strokes.append(TimedStroke(points: [pt], createdAt: CFAbsoluteTimeGetCurrent()))
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard !strokes.isEmpty else { return }
        let pt = convert(event.locationInWindow, from: nil)
        strokes[strokes.count - 1].points.append(pt)
        strokes[strokes.count - 1].createdAt = CFAbsoluteTimeGetCurrent()
        needsDisplay = true
    }

    private func pruneExpiredStrokes() {
        guard !strokes.isEmpty else { return }
        let now = CFAbsoluteTimeGetCurrent()
        strokes.removeAll { now - $0.createdAt > 3.5 }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let now = CFAbsoluteTimeGetCurrent()
        for stroke in strokes where stroke.points.count >= 2 {
            let age = now - stroke.createdAt
            let alpha = max(0, min(1.0, (3.5 - age) / 1.0))
            ctx.saveGState()
            ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.25, blue: 0.22, alpha: alpha))
            ctx.setLineWidth(4.5)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.beginPath()
            ctx.move(to: stroke.points[0])
            for p in stroke.points.dropFirst() { ctx.addLine(to: p) }
            ctx.strokePath()
            ctx.restoreGState()
        }
    }
}

private final class RecordingRegionBoundaryView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let border = bounds.insetBy(dx: 2.0, dy: 2.0)
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.25, blue: 0.22, alpha: 0.88))
        ctx.setLineWidth(1.5)
        ctx.setLineDash(phase: 0, lengths: [7, 5])
        ctx.stroke(border)
        ctx.restoreGState()
    }
}
