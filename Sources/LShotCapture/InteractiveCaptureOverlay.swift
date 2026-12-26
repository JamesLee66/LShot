import Foundation
import Combine
import AppKit
import SwiftUI
import Carbon
import LShotCore
import LShotGraphics

public enum InteractiveCaptureMode: String, CaseIterable, Sendable {
    case area
    case window
    case fullscreen
    case scrolling
    case record
    case ocr
    case translate

    /// Scope-only buttons displayed on the All-in-One (`⌘⇧5`) bottom toolbar (non-overlapping layout).
    /// Post-selection actions (`.scrolling`, `.record`, `.ocr`, `.translate`) live exclusively in the selection action bar.
    public static let allInOneScopeModes: [InteractiveCaptureMode] = [.area, .window, .fullscreen]

    public var usesRegionSelection: Bool {
        switch self {
        case .area, .scrolling, .record, .ocr, .translate:
            return true
        case .window, .fullscreen:
            return false
        }
    }

    public var confirmActionTitleKey: L10nKey {
        switch self {
        case .area, .window, .fullscreen:
            return .hudAllInOneConfirmCapture
        case .scrolling:
            return .hudConfirmScrolling
        case .record:
            return .hudConfirmRecord
        case .ocr:
            return .hudConfirmOCR
        case .translate:
            return .hudConfirmTranslate
        }
    }

    public var confirmActionSymbol: String {
        switch self {
        case .area, .window, .fullscreen:
            return "camera.fill"
        case .scrolling:
            return "arrow.up.and.down.square"
        case .record:
            return "record.circle.fill"
        case .ocr:
            return "text.viewfinder"
        case .translate:
            return "character.bubble.fill"
        }
    }
}

public enum CaptureImmediateIntent: Sendable {
    case standard
    case annotate
    case pin
}

public enum InteractiveCaptureOutcome: Sendable {
    case cancelled
    case capturedArea(image: CGImage, cocoaRect: CGRect, backingScale: Double, intent: CaptureImmediateIntent)
    case capturedWindow(DualLayerWindowCaptureResult)
    case capturedFullscreen(image: CGImage, backingScale: Double)
    case startScrollingCapture(cocoaRect: CGRect, backingScale: Double)
    case startScreenRecording(cocoaRect: CGRect?, windowID: CGWindowID?, preferGIF: Bool)
    case performOCR(image: CGImage, cocoaRect: CGRect, backingScale: Double)
    case performTranslate(image: CGImage, cocoaRect: CGRect, backingScale: Double)
}

/// Manages All-in-One (`⌘⇧5` resident 8-handle selection) & Area/Window (`⌘⇧4` instant release)
/// interactive overlay across all connected monitors, including translucent bright-blue window hover
/// with centered 64x64 app icon, high-DPI Pixel Magnifier + HEX Eyedropper, Crosshair, 1px/10px Nudge, and Self-Timer pill.
@MainActor
public final class InteractiveCaptureSession: ObservableObject {
    public static let shared = InteractiveCaptureSession()

    private var overlayWindows: [CaptureOverlayWindow] = []
    private var hudPanel: NSPanel?
    private var selectionActionPanel: NSPanel?
    private var selectionActionHosting: NSHostingView<ResidentSelectionActionBarView>?
    private weak var activeResidentOwnerCanvas: CaptureSelectionCanvasView?
    private var activeResidentRect: CGRect?
    private var timerPanel: NSPanel?
    private var countdownTimer: Timer?
    private var preOverlayMouseMonitor: Any?
    private var preOverlayPressAnchor: CGPoint?

    private var snapshots: [DisplaySnapshot] = []
    private var windowCandidates: [WindowCandidate] = []

    @Published public private(set) var isActive: Bool = false
    @Published public var currentMode: InteractiveCaptureMode = .area {
        didSet {
            for w in overlayWindows {
                w.canvasView.mode = currentMode
                w.canvasView.keepSelectionResidentOnMouseUp = isResidentSelectionSession && currentMode.usesRegionSelection
                w.canvasView.needsDisplay = true
            }
            if selectionActionPanel != nil, let rect = activeResidentRect {
                presentOrRepositionSelectionActionPanel(around: rect, ownerCanvas: activeResidentOwnerCanvas)
            }
        }
    }
    @Published public var showAllInOneToolbar: Bool = false
    @Published public var isResidentSelectionSession: Bool = false
    @Published public var lockedAspectRatio: AspectRatioPreset = .auto {
        didSet { overlayWindows.forEach { $0.canvasView.lockedAspect = lockedAspectRatio } }
    }
    public var useTimerDelay: Int = 0

    private var completionHandler: ((InteractiveCaptureOutcome) -> Void)?

    public init() {}

    public func beginSession(
        initialMode: InteractiveCaptureMode,
        showToolbar: Bool,
        keepSelectionResident: Bool? = nil,
        completion: @escaping (InteractiveCaptureOutcome) -> Void
    ) {
        guard !isActive else { return }
        isActive = true
        showAllInOneToolbar = showToolbar
        isResidentSelectionSession = keepSelectionResident ?? showToolbar
        currentMode = initialMode
        lockedAspectRatio = .auto
        useTimerDelay = 0
        self.completionHandler = completion

        // Warm static font descriptors immediately & track any mouse press initiated before snapshot completes
        _ = OverlayTextStyle.badge
        preOverlayPressAnchor = ((NSEvent.pressedMouseButtons & 1) != 0) ? NSEvent.mouseLocation : nil
        removePreOverlayMouseMonitor()
        preOverlayMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] ev in
            let loc = NSEvent.mouseLocation
            let isDown = (ev.type == .leftMouseDown)
            Task { @MainActor [weak self] in
                guard let self, self.isActive, self.overlayWindows.isEmpty else { return }
                self.preOverlayPressAnchor = isDown ? loc : nil
            }
        }

        Task { @MainActor in
            do {
                let includeCursor = AppSettings.shared.includeCursorInScreenshots
                let captured = try await ScreenSnapshotService.shared.captureDisplaySnapshotsAndWindows(includeCursor: includeCursor)
                guard self.isActive else { return }
                self.snapshots = captured.snapshots
                self.windowCandidates = captured.windows
                self.presentOverlays()
            } catch {
                self.finish(with: .cancelled)
            }
        }
    }

    public func selectModeFromToolbar(_ newMode: InteractiveCaptureMode) {
        guard isActive else { return }
        TooltipCenter.shared.dismissForInteraction()
        if newMode == .fullscreen {
            handleFullscreenConfirmed()
            return
        }
        currentMode = newMode
        if !newMode.usesRegionSelection {
            for w in overlayWindows {
                w.canvasView.clearResidentSelection()
                if newMode == .window {
                    w.canvasView.refreshWindowHoverAtCurrentMouse()
                }
            }
            dismissSelectionActionPanel()
        } else if let rect = activeResidentRect {
            presentOrRepositionSelectionActionPanel(around: rect, ownerCanvas: activeResidentOwnerCanvas)
        }
    }

    public func confirmActiveResidentSelection() {
        guard let r = activeResidentRect else { return }
        handleRegionConfirmed(r, intent: .standard)
    }

    /// Immediately captures `AppSettings.shared.lastCaptureRect` as a standard screenshot and closes All-in-One,
    /// matching the `⌘⇧6` (`Capture Previous Area`) direct shortcut behavior.
    public func capturePreviousAreaImmediate() {
        guard isActive, let prevRect = AppSettings.shared.lastCaptureRect else { return }
        TooltipCenter.shared.dismissForInteraction()
        currentMode = .area
        handleRegionConfirmed(prevRect, intent: .standard)
    }

    /// Toggles `includeCursorInScreenshots` and silently refreshes frozen display snapshots without flickering the overlay.
    public func toggleIncludeCursorDuringSession() {
        TooltipCenter.shared.dismissForInteraction()
        AppSettings.shared.includeCursorInScreenshots.toggle()
        let includeCursor = AppSettings.shared.includeCursorInScreenshots
        guard isActive, AppSettings.shared.freezeScreenDuringCapture else { return }
        Task { @MainActor [weak self] in
            guard let self, self.isActive else { return }
            if let refreshed = try? await ScreenSnapshotService.shared.captureDisplaySnapshotsAndWindows(includeCursor: includeCursor) {
                guard self.isActive else { return }
                self.snapshots = refreshed.snapshots
                for win in self.overlayWindows {
                    if let match = refreshed.snapshots.first(where: { $0.displayID == win.canvasView.snapshot.displayID }) {
                        win.updateSnapshot(match)
                    }
                }
            }
        }
    }

    private func removePreOverlayMouseMonitor() {
        if let mon = preOverlayMouseMonitor {
            NSEvent.removeMonitor(mon)
            preOverlayMouseMonitor = nil
        }
    }

    /// Launches a non-blocking corner countdown pill so users can open hover menus/tooltips before capture fires.
    public func beginSelfTimerCapture(
        seconds: Int,
        targetAction: @escaping () -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        dismissTimerHUD()
        var remaining = max(1, seconds)
        let cancelCountdown: () -> Void = { [weak self] in
            self?.dismissTimerHUD()
            onCancel?()
        }
        let panel = makeTimerPillPanel(secondsRemaining: remaining, onCancel: cancelCountdown)
        self.timerPanel = panel
        panel.orderFrontRegardless()
        SoundEffectsPlayer.play(.timerTick)

        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            Task { @MainActor in
                guard let self else { t.invalidate(); return }
                remaining -= 1
                if remaining > 0 {
                    SoundEffectsPlayer.play(.timerTick)
                    self.updateTimerPill(secondsRemaining: remaining, onCancel: cancelCountdown)
                } else {
                    t.invalidate()
                    self.dismissTimerHUD()
                    // Wait 60ms for pill window compositor fade-out before shutter fires
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    targetAction()
                }
            }
        }
    }

    public func cancelSession() {
        finish(with: .cancelled)
    }

    /// Computes a fixed horizontal slot width capable of holding every `AspectRatioPreset` label in the active language
    /// without altering the All-in-One bottom toolbar capsule width when switching presets.
    public nonisolated static func aspectMenuSlotWidth(freeLabel: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let labels = AspectRatioPreset.allCases.map {
            $0 == .auto ? freeLabel : $0.rawValue
        }
        let maxTextW = labels.map {
            ceil((($0 as NSString).size(withAttributes: [.font: font])).width)
        }.max() ?? 36
        return maxTextW + 42
    }

    // MARK: - Overlay Setup

    private func presentOverlays() {
        let pendingAnchor = preOverlayPressAnchor
        preOverlayPressAnchor = nil
        removePreOverlayMouseMonitor()

        let primaryH = ScreenSnapshotService.primaryScreenHeight
        let freezeBackdrop = AppSettings.shared.freezeScreenDuringCapture
        let mouseLoc = NSEvent.mouseLocation

        for snap in snapshots {
            guard let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == snap.displayID
            }) else { continue }

            let win = CaptureOverlayWindow(
                screen: screen,
                snapshot: snap,
                windowCandidates: windowCandidates,
                primaryScreenHeight: primaryH,
                initialMode: currentMode,
                keepSelectionResidentOnMouseUp: isResidentSelectionSession && currentMode.usesRegionSelection,
                renderFrozenBackdrop: freezeBackdrop
            )
            win.canvasView.onModeToggleSpacebar = { [weak self] in
                guard let self else { return }
                let nextMode: InteractiveCaptureMode = (self.currentMode == .window) ? .area : .window
                self.selectModeFromToolbar(nextMode)
            }
            win.canvasView.onCancel = { [weak self] in
                self?.finish(with: .cancelled)
            }
            win.canvasView.onSelectionConfirmed = { [weak self] globalCocoaRect in
                self?.handleRegionConfirmed(globalCocoaRect, intent: .standard)
            }
            win.canvasView.onResidentSelectionUpdated = { [weak self, weak win] globalCocoaRect in
                guard let self else { return }
                self.activeResidentRect = globalCocoaRect
                self.activeResidentOwnerCanvas = win?.canvasView
                if let globalCocoaRect {
                    self.presentOrRepositionSelectionActionPanel(around: globalCocoaRect, ownerCanvas: win?.canvasView)
                } else {
                    self.dismissSelectionActionPanel()
                }
            }
            win.canvasView.onRequestCustomSizeInput = { [weak self, weak win] currentGlobalRect in
                self?.promptCustomSelectionSize(currentGlobalRect: currentGlobalRect, canvas: win?.canvasView)
            }
            win.canvasView.onWindowClicked = { [weak self] candidate, omitShadow in
                self?.handleWindowConfirmed(candidate, omitShadow: omitShadow)
            }
            overlayWindows.append(win)
        }

        let activeOverlay = overlayWindows.first(where: { $0.frame.contains(mouseLoc) }) ?? overlayWindows.first
        for win in overlayWindows where win !== activeOverlay {
            win.orderFrontRegardless()
        }
        activeOverlay?.makeKeyAndOrderFront(nil)

        if let anchor = pendingAnchor,
           (NSEvent.pressedMouseButtons & 1) != 0,
           currentMode.usesRegionSelection,
           let targetWin = overlayWindows.first(where: { $0.frame.contains(anchor) }) ?? activeOverlay {
            targetWin.canvasView.beginPrestartedDrag(globalStart: anchor, globalCurrent: mouseLoc)
        } else if currentMode == .window {
            activeOverlay?.canvasView.refreshWindowHoverAtCurrentMouse()
        }

        if showAllInOneToolbar {
            presentAllInOneToolbar()
        }
    }

    private func presentAllInOneToolbar() {
        guard let mainScreen = NSScreen.main ?? NSScreen.screens.first else { return }
        let toolbarView = AllInOneToolbarView(
            session: self,
            onTriggerTimer: { [weak self] secs in
                guard let self else { return }
                let capturedRect = self.activeResidentRect
                if let capturedRect {
                    AppSettings.shared.lastCaptureRect = capturedRect
                }
                let cb = self.completionHandler
                self.completionHandler = nil
                self.teardownWindows()
                self.snapshots.removeAll()
                self.windowCandidates.removeAll()
                self.isActive = false

                self.beginSelfTimerCapture(
                    seconds: secs,
                    targetAction: {
                        Task { @MainActor in
                            let includeCursor = AppSettings.shared.includeCursorInScreenshots
                            if let rect = capturedRect {
                                if let (img, scale) = try? await ScreenSnapshotService.shared.captureRegion(
                                    cocoaRect: rect,
                                    fromSnapshots: nil,
                                    includeCursor: includeCursor
                                ) {
                                    SoundEffectsPlayer.play(.shutter)
                                    cb?(.capturedArea(image: img, cocoaRect: rect, backingScale: scale, intent: .standard))
                                } else {
                                    cb?(.cancelled)
                                }
                            } else if let snaps = try? await ScreenSnapshotService.shared.captureAllDisplaySnapshots(
                                includeCursor: includeCursor
                            ), !snaps.isEmpty {
                                let mouse = NSEvent.mouseLocation
                                let chosen = snaps.first(where: { $0.cocoaFrame.contains(mouse) }) ?? snaps[0]
                                SoundEffectsPlayer.play(.shutter)
                                cb?(.capturedFullscreen(image: chosen.image, backingScale: chosen.backingScale))
                            } else {
                                cb?(.cancelled)
                            }
                        }
                    },
                    onCancel: {
                        cb?(.cancelled)
                    }
                )
            },
            onClose: { [weak self] in
                self?.finish(with: .cancelled)
            }
        )
        let hosting = NSHostingView(rootView: toolbarView)
        hosting.layoutSubtreeIfNeeded()
        let width = max(420, ceil(hosting.fittingSize.width))
        let height: CGFloat = 64
        let frame = CGRect(
            x: mainScreen.frame.midX - width / 2,
            y: mainScreen.frame.minY + 54,
            width: width,
            height: height
        )
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 2)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = hosting
        panel.orderFrontRegardless()
        self.hudPanel = panel
    }

    // MARK: - Confirm & Resident Selection Action Bar Handlers

    private func presentOrRepositionSelectionActionPanel(around globalRect: CGRect, ownerCanvas: CaptureSelectionCanvasView?) {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(globalRect) }) ?? NSScreen.main ?? NSScreen.screens.first!
        activeResidentOwnerCanvas = ownerCanvas

        if selectionActionPanel == nil {
            let barView = ResidentSelectionActionBarView(
                session: self,
                onConfirmPrimary: { [weak self] in
                    self?.confirmActiveResidentSelection()
                },
                onAnnotate: { [weak self] in
                    if let r = self?.activeResidentRect { self?.handleRegionConfirmed(r, intent: .annotate) }
                },
                onPin: { [weak self] in
                    if let r = self?.activeResidentRect { self?.handleRegionConfirmed(r, intent: .pin) }
                },
                onScroll: { [weak self] in
                    guard let self, let r = self.activeResidentRect else { return }
                    self.currentMode = .scrolling
                    self.handleRegionConfirmed(r, intent: .standard)
                },
                onRecordVideo: { [weak self] in
                    guard let self, let r = self.activeResidentRect else { return }
                    self.finish(with: .startScreenRecording(cocoaRect: r, windowID: nil, preferGIF: false))
                },
                onRecordGIF: { [weak self] in
                    guard let self, let r = self.activeResidentRect else { return }
                    self.finish(with: .startScreenRecording(cocoaRect: r, windowID: nil, preferGIF: true))
                },
                onOCR: { [weak self] in
                    guard let self, let r = self.activeResidentRect else { return }
                    self.currentMode = .ocr
                    self.handleRegionConfirmed(r, intent: .standard)
                },
                onTranslate: { [weak self] in
                    guard let self, let r = self.activeResidentRect else { return }
                    self.currentMode = .translate
                    self.handleRegionConfirmed(r, intent: .standard)
                },
                onCustomSize: { [weak self] in
                    if let r = self?.activeResidentRect {
                        self?.promptCustomSelectionSize(currentGlobalRect: r, canvas: self?.activeResidentOwnerCanvas)
                    }
                }
            )
            let hosting = NSHostingView(rootView: barView)
            hosting.layoutSubtreeIfNeeded()
            let barW = max(504, ceil(hosting.fittingSize.width))
            let barH: CGFloat = 44
            let barFrame = computeSelectionBarFrame(around: globalRect, on: screen, barW: barW, barH: barH)

            let p = NSPanel(contentRect: barFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 3)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.contentView = hosting
            p.orderFrontRegardless()
            self.selectionActionHosting = hosting
            self.selectionActionPanel = p
        } else {
            selectionActionHosting?.layoutSubtreeIfNeeded()
            let fittedW = selectionActionHosting?.fittingSize.width ?? 504
            let barW = max(504, ceil(fittedW))
            let barH: CGFloat = 44
            let barFrame = computeSelectionBarFrame(around: globalRect, on: screen, barW: barW, barH: barH)
            selectionActionPanel?.setFrame(barFrame, display: true, animate: false)
        }
    }

    private func computeSelectionBarFrame(around globalRect: CGRect, on screen: NSScreen, barW: CGFloat, barH: CGFloat) -> CGRect {
        let minX = screen.frame.minX + 12
        let maxX = max(minX, screen.frame.maxX - barW - 12)
        let clampedX = min(max(globalRect.midX - barW * 0.5, minX), maxX)
        let preferBelowY = globalRect.minY - barH - 36
        let bottomClearance: CGFloat = showAllInOneToolbar ? 124 : 20
        let finalY = preferBelowY >= (screen.frame.minY + bottomClearance)
            ? preferBelowY
            : min(globalRect.maxY + 12, screen.frame.maxY - barH - 12)
        return CGRect(x: clampedX, y: finalY, width: barW, height: barH)
    }

    private func dismissSelectionActionPanel() {
        TooltipCenter.shared.hideAll()
        selectionActionPanel?.orderOut(nil)
        selectionActionPanel = nil
        selectionActionHosting = nil
        activeResidentOwnerCanvas = nil
        activeResidentRect = nil
    }

    private func promptCustomSelectionSize(currentGlobalRect: CGRect, canvas: CaptureSelectionCanvasView?) {
        NSApp.activate(ignoringOtherApps: true)
        let l10n = LocalizationManager.shared
        let alert = NSAlert()
        alert.messageText = l10n.tr(.hudCustomSizePrompt)
        alert.addButton(withTitle: l10n.tr(.actionApply))
        alert.addButton(withTitle: l10n.tr(.actionCancel))

        let container = NSView(frame: CGRect(x: 0, y: 0, width: 230, height: 32))
        let wField = NSTextField(frame: CGRect(x: 0, y: 4, width: 96, height: 24))
        wField.stringValue = "\(Int(round(currentGlobalRect.width)))"
        let sep = NSTextField(labelWithString: "×")
        sep.frame = CGRect(x: 106, y: 6, width: 18, height: 20)
        sep.alignment = .center
        let hField = NSTextField(frame: CGRect(x: 130, y: 4, width: 96, height: 24))
        hField.stringValue = "\(Int(round(currentGlobalRect.height)))"
        container.addSubview(wField)
        container.addSubview(sep)
        container.addSubview(hField)
        alert.accessoryView = container

        if alert.runModal() == .alertFirstButtonReturn,
           let newW = Double(wField.stringValue.trimmingCharacters(in: .whitespaces)),
           let newH = Double(hField.stringValue.trimmingCharacters(in: .whitespaces)),
           newW >= 8, newH >= 8 {
            canvas?.applyCustomPointSize(width: CGFloat(newW), height: CGFloat(newH))
        }
    }

    private func handleRegionConfirmed(_ rect: CGRect, intent: CaptureImmediateIntent) {
        AppSettings.shared.lastCaptureRect = rect
        let mode = currentMode
        let useFrozen = AppSettings.shared.freezeScreenDuringCapture
        let snaps: [DisplaySnapshot]? = useFrozen ? snapshots : nil

        switch mode {
        case .scrolling:
            let scale = snapshots.first?.backingScale ?? 2.0
            finish(with: .startScrollingCapture(cocoaRect: rect, backingScale: scale))
        case .record:
            finish(with: .startScreenRecording(cocoaRect: rect, windowID: nil, preferGIF: false))
        case .ocr:
            if !useFrozen { teardownWindows() }
            Task { @MainActor in
                if let (img, scale) = try? await ScreenSnapshotService.shared.captureRegion(cocoaRect: rect, fromSnapshots: snaps) {
                    finish(with: .performOCR(image: img, cocoaRect: rect, backingScale: scale))
                } else {
                    finish(with: .cancelled)
                }
            }
        case .translate:
            if !useFrozen { teardownWindows() }
            Task { @MainActor in
                if let (img, scale) = try? await ScreenSnapshotService.shared.captureRegion(cocoaRect: rect, fromSnapshots: snaps) {
                    finish(with: .performTranslate(image: img, cocoaRect: rect, backingScale: scale))
                } else {
                    finish(with: .cancelled)
                }
            }
        default:
            if !useFrozen { teardownWindows() }
            Task { @MainActor in
                if let (img, scale) = try? await ScreenSnapshotService.shared.captureRegion(cocoaRect: rect, fromSnapshots: snaps) {
                    SoundEffectsPlayer.play(.shutter)
                    finish(with: .capturedArea(image: img, cocoaRect: rect, backingScale: scale, intent: intent))
                } else {
                    finish(with: .cancelled)
                }
            }
        }
    }

    private func handleWindowConfirmed(_ candidate: WindowCandidate, omitShadow: Bool) {
        if currentMode == .record {
            finish(with: .startScreenRecording(cocoaRect: nil, windowID: candidate.windowID, preferGIF: false))
            return
        }
        // Hide overlays before live independent window capture
        teardownWindows()
        Task { @MainActor in
            do {
                let res = try await ScreenSnapshotService.shared.captureWindowDualLayer(
                    windowID: candidate.windowID,
                    omitShadow: omitShadow,
                    includeCursor: AppSettings.shared.includeCursorInScreenshots
                )
                SoundEffectsPlayer.play(.shutter)
                finish(with: .capturedWindow(res))
            } catch {
                finish(with: .cancelled)
            }
        }
    }

    private func handleFullscreenConfirmed() {
        let mouseLoc = NSEvent.mouseLocation
        let targetSnap = snapshots.first(where: { $0.cocoaFrame.contains(mouseLoc) }) ?? snapshots.first
        guard let snap = targetSnap else {
            finish(with: .cancelled)
            return
        }
        if currentMode == .record {
            finish(with: .startScreenRecording(cocoaRect: snap.cocoaFrame, windowID: nil, preferGIF: false))
            return
        }
        SoundEffectsPlayer.play(.shutter)
        finish(with: .capturedFullscreen(image: snap.image, backingScale: snap.backingScale))
    }

    private func finish(with outcome: InteractiveCaptureOutcome) {
        teardownWindows()
        snapshots.removeAll()
        windowCandidates.removeAll()
        isActive = false
        let cb = completionHandler
        completionHandler = nil
        cb?(outcome)
    }

    private func teardownWindows() {
        removePreOverlayMouseMonitor()
        preOverlayPressAnchor = nil
        TooltipCenter.shared.hideAll()
        dismissSelectionActionPanel()
        hudPanel?.orderOut(nil)
        hudPanel = nil
        for w in overlayWindows {
            w.orderOut(nil)
        }
        overlayWindows.removeAll()
    }

    // MARK: - Self-Timer Pill Helpers

    private func makeTimerPillPanel(secondsRemaining: Int, onCancel: @escaping () -> Void) -> NSPanel {
        let screen = NSScreen.main ?? NSScreen.screens.first!
        let rect = CGRect(x: screen.visibleFrame.maxX - 240, y: screen.visibleFrame.maxY - 68, width: 220, height: 48)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: TimerCountdownPillView(seconds: secondsRemaining, onCancel: onCancel))
        return panel
    }

    private func updateTimerPill(secondsRemaining: Int, onCancel: @escaping () -> Void) {
        timerPanel?.contentView = NSHostingView(rootView: TimerCountdownPillView(seconds: secondsRemaining, onCancel: onCancel))
    }

    private func dismissTimerHUD() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        timerPanel?.orderOut(nil)
        timerPanel = nil
    }
}

// MARK: - Overlay Window & Interactive Selection Canvas (Magnifier, Crosshair, Nudge, Eyedropper)

private enum OverlayTextStyle {
    static let loupeInfo: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
        .foregroundColor: NSColor.white
    ]
    static let badge: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
        .foregroundColor: NSColor.white
    ]
    static let windowMeta: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
        .foregroundColor: NSColor.white
    ]
    static let hint: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
        .foregroundColor: NSColor.white
    ]
}

private final class FrozenBackdropView: NSView {
    init(frame: CGRect, image: CGImage, scale: CGFloat) {
        super.init(frame: frame)
        self.wantsLayer = true
        self.layer?.contents = image
        self.layer?.contentsGravity = .resize
        self.layer?.contentsScale = scale
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func updateImage(_ image: CGImage, scale: CGFloat) {
        self.layer?.contents = image
        self.layer?.contentsScale = scale
    }
}

/// Pure GPU `CALayer` crosshair lines (zero CPU canvas backing-store writes, 0% possibility of ghost lines).
private final class CrosshairHairlineOverlayView: NSView {
    private let horizontalLine = CALayer()
    private let verticalLine = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        let lineColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.45)
        horizontalLine.backgroundColor = lineColor
        verticalLine.backgroundColor = lineColor
        self.layer?.addSublayer(horizontalLine)
        self.layer?.addSublayer(verticalLine)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func updatePosition(_ point: CGPoint, visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.isHidden = !visible
        if visible {
            horizontalLine.frame = CGRect(x: 0, y: floor(point.y), width: bounds.width, height: 1)
            verticalLine.frame = CGRect(x: floor(point.x), y: 0, width: 1, height: bounds.height)
        }
        CATransaction.commit()
    }
}

/// Self-contained compact floating Magnifier Loupe + HEX/Coord capsule view.
/// Moves via GPU view frame updates (`CATransaction.setDisableActions(true)`) so it never leaves residue on the full-screen canvas.
private final class MagnifierLoupeOverlayView: NSView {
    static let viewSize = CGSize(width: 300, height: 172)
    static let loupeDiameter: CGFloat = 126

    var snapshot: DisplaySnapshot
    var cursorInCanvas: CGPoint = .zero
    var sampledColor: RGBAColor = .white
    var copiedColorToast: String?

    init(snapshot: DisplaySnapshot) {
        self.snapshot = snapshot
        super.init(frame: CGRect(origin: .zero, size: Self.viewSize))
        self.wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func updateState(
        cursorInCanvas: CGPoint,
        canvasBounds: CGRect,
        sampledColor: RGBAColor,
        copiedColorToast: String?,
        visible: Bool
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.isHidden = !visible
        if visible {
            self.cursorInCanvas = cursorInCanvas
            self.sampledColor = sampledColor
            self.copiedColorToast = copiedColorToast

            let d = Self.loupeDiameter
            var loupeOriginX = cursorInCanvas.x + 22
            var loupeOriginY = cursorInCanvas.y - d - 22
            if loupeOriginX + d + 12 > canvasBounds.width {
                loupeOriginX = cursorInCanvas.x - d - 22
            }
            if loupeOriginY < 48 {
                loupeOriginY = cursorInCanvas.y + 22
            }
            let viewX = round(loupeOriginX + d * 0.5 - Self.viewSize.width * 0.5)
            let viewY = round(loupeOriginY - 32)
            self.frame = CGRect(origin: CGPoint(x: viewX, y: viewY), size: Self.viewSize)
            self.needsDisplay = true
        }
        CATransaction.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let d = Self.loupeDiameter
        let loupeRect = CGRect(
            x: round((bounds.width - d) * 0.5),
            y: 32,
            width: d,
            height: d
        )

        let sampleSpanPt: CGFloat = 15
        let canvasH = CGFloat(snapshot.image.height) / max(CGFloat(snapshot.backingScale), 1.0)
        let sampleTopLeftX = (cursorInCanvas.x - sampleSpanPt * 0.5) * snapshot.backingScale
        let sampleTopLeftY = (canvasH - cursorInCanvas.y - sampleSpanPt * 0.5) * snapshot.backingScale
        let cropPx = CGRect(
            x: max(0, sampleTopLeftX),
            y: max(0, sampleTopLeftY),
            width: sampleSpanPt * snapshot.backingScale,
            height: sampleSpanPt * snapshot.backingScale
        )

        ctx.saveGState()
        let circlePath = CGPath(ellipseIn: loupeRect, transform: nil)
        ctx.addPath(circlePath)
        ctx.clip()
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 1))
        ctx.fill(loupeRect)
        if let sub = snapshot.image.cropping(to: cropPx) {
            ctx.interpolationQuality = .none
            ctx.draw(sub, in: loupeRect)
        }

        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18))
        ctx.setLineWidth(0.5)
        let step = d / sampleSpanPt
        for i in 1..<Int(sampleSpanPt) {
            let off = CGFloat(i) * step
            ctx.move(to: CGPoint(x: loupeRect.minX + off, y: loupeRect.minY))
            ctx.addLine(to: CGPoint(x: loupeRect.minX + off, y: loupeRect.maxY))
            ctx.move(to: CGPoint(x: loupeRect.minX, y: loupeRect.minY + off))
            ctx.addLine(to: CGPoint(x: loupeRect.maxX, y: loupeRect.minY + off))
        }
        ctx.strokePath()

        let centerBox = CGRect(
            x: loupeRect.midX - step * 0.5,
            y: loupeRect.midY - step * 0.5,
            width: step,
            height: step
        )
        ctx.setStrokeColor(CGColor(srgbRed: 0.25, green: 0.72, blue: 1.0, alpha: 0.95))
        ctx.setLineWidth(1.5)
        ctx.stroke(centerBox)
        ctx.restoreGState()

        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.9))
        ctx.setLineWidth(2.5)
        ctx.strokeEllipse(in: loupeRect)

        let infoText = copiedColorToast ?? "\(sampledColor.hexString) · (\(Int(cursorInCanvas.x)), \(Int(cursorInCanvas.y)))"
        let attrStr = NSAttributedString(string: infoText, attributes: OverlayTextStyle.loupeInfo)
        let ts = attrStr.size()
        let footerW = min(bounds.width - 8, ts.width + 30)
        let footerRect = CGRect(x: loupeRect.midX - footerW * 0.5, y: 6, width: footerW, height: 21)
        ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 0.92))
        ctx.addPath(CGPath(roundedRect: footerRect, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.fillPath()

        let dotRect = CGRect(x: footerRect.minX + 7, y: footerRect.minY + 5, width: 11, height: 11)
        ctx.setFillColor(sampledColor.cgColor)
        ctx.fillEllipse(in: dotRect)
        attrStr.draw(at: CGPoint(x: dotRect.maxX + 6, y: footerRect.minY + (21 - ts.height) * 0.5))
    }
}

private final class CaptureOverlayWindow: NSPanel {
    let canvasView: CaptureSelectionCanvasView
    private var backdropView: FrozenBackdropView?

    init(
        screen: NSScreen,
        snapshot: DisplaySnapshot,
        windowCandidates: [WindowCandidate],
        primaryScreenHeight: CGFloat,
        initialMode: InteractiveCaptureMode,
        keepSelectionResidentOnMouseUp: Bool,
        renderFrozenBackdrop: Bool
    ) {
        let boundsRect = CGRect(origin: .zero, size: screen.frame.size)
        self.canvasView = CaptureSelectionCanvasView(
            frame: boundsRect,
            screenOrigin: screen.frame.origin,
            snapshot: snapshot,
            windowCandidates: windowCandidates,
            primaryScreenHeight: primaryScreenHeight,
            mode: initialMode,
            keepSelectionResidentOnMouseUp: keepSelectionResidentOnMouseUp,
            renderFrozenBackdrop: renderFrozenBackdrop
        )
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isFloatingPanel = true
        self.hidesOnDeactivate = false
        self.becomesKeyOnlyIfNeeded = false
        self.isReleasedWhenClosed = false
        self.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        self.isOpaque = renderFrozenBackdrop
        self.backgroundColor = renderFrozenBackdrop ? .black : .clear
        self.hasShadow = false
        self.acceptsMouseMovedEvents = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let container = NSView(frame: boundsRect)
        if renderFrozenBackdrop {
            let backdrop = FrozenBackdropView(
                frame: boundsRect,
                image: snapshot.image,
                scale: CGFloat(snapshot.backingScale)
            )
            backdrop.autoresizingMask = [.width, .height]
            container.addSubview(backdrop)
            self.backdropView = backdrop
        }
        canvasView.autoresizingMask = [.width, .height]
        container.addSubview(canvasView)
        self.contentView = container
        self.initialFirstResponder = canvasView
        self.makeFirstResponder(canvasView)
    }

    func updateSnapshot(_ newSnapshot: DisplaySnapshot) {
        canvasView.updateSnapshot(newSnapshot)
        backdropView?.updateImage(newSnapshot.image, scale: CGFloat(newSnapshot.backingScale))
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class CaptureSelectionCanvasView: NSView {
    let screenOrigin: CGPoint
    var snapshot: DisplaySnapshot
    let windowCandidates: [WindowCandidate]
    let primaryScreenHeight: CGFloat
    let renderFrozenBackdrop: Bool

    var mode: InteractiveCaptureMode {
        didSet {
            syncFloatingPointerOverlays()
        }
    }
    var lockedAspect: AspectRatioPreset = .auto
    var keepSelectionResidentOnMouseUp: Bool {
        didSet {
            syncFloatingPointerOverlays()
        }
    }

    var onModeToggleSpacebar: (() -> Void)?
    var onCancel: (() -> Void)?
    var onSelectionConfirmed: ((CGRect) -> Void)?
    var onResidentSelectionUpdated: ((CGRect?) -> Void)?
    var onRequestCustomSizeInput: ((CGRect) -> Void)?
    var onWindowClicked: ((WindowCandidate, Bool) -> Void)?

    private var cursorPoint: CGPoint = .zero
    private var isCursorInside: Bool = false
    private var dragAnchor: CGPoint?
    private var selectionRect: CGRect?
    private var isDraggingSelection = false
    private var isMovingResidentSelection = false
    private var activeResizeHandle: (CanvasResizeHandle, CGRect)?
    private var lastDimensionBadgeRect: CGRect?
    private var isSpacebarPanning = false
    private var isOptionKeyHeld = false
    private var hoveredWindow: WindowCandidate?
    private var appIconCache: [pid_t: NSImage] = [:]
    private var copiedColorToast: String?

    private var trackingAreaRef: NSTrackingArea?
    private var lastDynamicRects: [CGRect] = []
    private let crosshairOverlay: CrosshairHairlineOverlayView
    private let magnifierOverlay: MagnifierLoupeOverlayView
    private static let samplerColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init(
        frame: CGRect,
        screenOrigin: CGPoint,
        snapshot: DisplaySnapshot,
        windowCandidates: [WindowCandidate],
        primaryScreenHeight: CGFloat,
        mode: InteractiveCaptureMode,
        keepSelectionResidentOnMouseUp: Bool,
        renderFrozenBackdrop: Bool
    ) {
        self.screenOrigin = screenOrigin
        self.snapshot = snapshot
        self.windowCandidates = windowCandidates
        self.primaryScreenHeight = primaryScreenHeight
        self.mode = mode
        self.keepSelectionResidentOnMouseUp = keepSelectionResidentOnMouseUp
        self.renderFrozenBackdrop = renderFrozenBackdrop
        self.crosshairOverlay = CrosshairHairlineOverlayView(frame: CGRect(origin: .zero, size: frame.size))
        self.magnifierOverlay = MagnifierLoupeOverlayView(snapshot: snapshot)

        let mouseGlobal = NSEvent.mouseLocation
        let screenRect = CGRect(origin: screenOrigin, size: frame.size)
        self.isCursorInside = screenRect.contains(mouseGlobal)
        self.cursorPoint = CGPoint(
            x: min(max(mouseGlobal.x - screenOrigin.x, 0), frame.width),
            y: min(max(mouseGlobal.y - screenOrigin.y, 0), frame.height)
        )
        super.init(frame: frame)
        self.wantsLayer = true

        crosshairOverlay.autoresizingMask = [.width, .height]
        addSubview(crosshairOverlay)
        addSubview(magnifierOverlay)
        syncFloatingPointerOverlays()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func updateSnapshot(_ newSnapshot: DisplaySnapshot) {
        self.snapshot = newSnapshot
        self.magnifierOverlay.snapshot = newSnapshot
        syncFloatingPointerOverlays()
        needsDisplay = true
    }

    private func syncFloatingPointerOverlays() {
        let hasParkedResident = keepSelectionResidentOnMouseUp && !isDraggingSelection && (selectionRect?.width ?? 0) >= 4
        let showAssistants = isCursorInside && mode != .window && !hasParkedResident
        let showCross = showAssistants && AppSettings.shared.showCrosshair
        let showMag = showAssistants && AppSettings.shared.showMagnifier

        crosshairOverlay.updatePosition(cursorPoint, visible: showCross)
        let color = showMag ? samplePixelColor(atLocalPoint: cursorPoint) : .white
        magnifierOverlay.updateState(
            cursorInCanvas: cursorPoint,
            canvasBounds: bounds,
            sampledColor: color,
            copiedColorToast: copiedColorToast,
            visible: showMag
        )
    }

    func clearResidentSelection() {
        guard selectionRect != nil else { return }
        selectionRect = nil
        activeResizeHandle = nil
        isMovingResidentSelection = false
        isDraggingSelection = false
        invalidateInteractiveRegions()
        syncFloatingPointerOverlays()
    }

    func refreshWindowHoverAtCurrentMouse() {
        let mouseGlobal = NSEvent.mouseLocation
        let screenRect = CGRect(origin: screenOrigin, size: bounds.size)
        isCursorInside = screenRect.contains(mouseGlobal)
        cursorPoint = CGPoint(
            x: min(max(mouseGlobal.x - screenOrigin.x, 0), bounds.width),
            y: min(max(mouseGlobal.y - screenOrigin.y, 0), bounds.height)
        )
        if mode == .window {
            updateHoveredWindow()
        }
        invalidateInteractiveRegions()
        syncFloatingPointerOverlays()
    }

    func beginPrestartedDrag(globalStart: CGPoint, globalCurrent: CGPoint) {
        isCursorInside = true
        let localStart = CGPoint(
            x: min(max(globalStart.x - screenOrigin.x, 0), bounds.width),
            y: min(max(globalStart.y - screenOrigin.y, 0), bounds.height)
        )
        let localCurrent = CGPoint(
            x: min(max(globalCurrent.x - screenOrigin.x, 0), bounds.width),
            y: min(max(globalCurrent.y - screenOrigin.y, 0), bounds.height)
        )
        dragAnchor = localStart
        cursorPoint = localCurrent
        isDraggingSelection = true
        selectionRect = freeDragRect(anchor: localStart, to: localCurrent, modifiers: NSEvent.modifierFlags)
        invalidateInteractiveRegions()
        syncFloatingPointerOverlays()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    private func currentDynamicRects() -> [CGRect] {
        var rects: [CGRect] = []
        if let sel = selectionRect, sel.width > 0 || sel.height > 0 {
            let selExpanded = sel.insetBy(dx: -18, dy: -18)
            let badgeArea = CGRect(
                x: sel.minX - 16,
                y: sel.minY - 52,
                width: max(sel.width, 420) + 32,
                height: sel.height + 104
            )
            rects.append(selExpanded.union(badgeArea))
        }
        if let badge = lastDimensionBadgeRect {
            rects.append(badge.insetBy(dx: -10, dy: -10))
        }
        if mode == .window, let win = hoveredWindow {
            let cocoaGlobal = ScreenSnapshotService.quartzToCocoaRect(
                win.frameInQuartzScreen,
                primaryScreenHeight: primaryScreenHeight
            )
            let localHR = cocoaGlobal.offsetBy(dx: -screenOrigin.x, dy: -screenOrigin.y).intersection(bounds)
            if !localHR.isNull && !localHR.isEmpty {
                rects.append(localHR.insetBy(dx: -180, dy: -90))
            }
        }
        return rects
    }

    private func invalidateInteractiveRegions() {
        let fresh = currentDynamicRects()
        for r in lastDynamicRects + fresh {
            let clipped = r.intersection(bounds)
            if !clipped.isNull && !clipped.isEmpty {
                setNeedsDisplay(clipped)
            }
        }
        lastDynamicRects = fresh
    }

    private func freeDragRect(anchor: CGPoint, to pt: CGPoint, modifiers: NSEvent.ModifierFlags) -> CGRect {
        var dx = pt.x - anchor.x
        var dy = pt.y - anchor.y

        if let ratio = lockedAspect.numericRatio {
            let targetAbsY = abs(dx) / CGFloat(ratio)
            dy = dy >= 0 ? targetAbsY : -targetAbsY
        } else if modifiers.contains(.shift) {
            let side = max(abs(dx), abs(dy))
            dx = dx >= 0 ? side : -side
            dy = dy >= 0 ? side : -side
        }

        if modifiers.contains(.option) {
            return CGRect(
                x: anchor.x - abs(dx),
                y: anchor.y - abs(dy),
                width: abs(dx) * 2,
                height: abs(dy) * 2
            ).intersection(bounds)
        }
        return CGRect(
            x: min(anchor.x, anchor.x + dx),
            y: min(anchor.y, anchor.y + dy),
            width: abs(dx),
            height: abs(dy)
        ).intersection(bounds)
    }

    // MARK: - Mouse & Keyboard Handling

    override func mouseEntered(with event: NSEvent) {
        isCursorInside = true
        cursorPoint = convert(event.locationInWindow, from: nil)
        syncFloatingPointerOverlays()
    }

    override func mouseExited(with event: NSEvent) {
        if !isDraggingSelection {
            isCursorInside = false
            syncFloatingPointerOverlays()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        isCursorInside = true
        cursorPoint = convert(event.locationInWindow, from: nil)
        if mode == .window {
            let oldWinID = hoveredWindow?.windowID
            updateHoveredWindow()
            if hoveredWindow?.windowID != oldWinID {
                invalidateInteractiveRegions()
            }
        }
        syncFloatingPointerOverlays()
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func flagsChanged(with event: NSEvent) {
        let opt = event.modifierFlags.contains(.option)
        if opt != isOptionKeyHeld {
            isOptionKeyHeld = opt
            needsDisplay = true
        }
    }

    func applyCustomPointSize(width: CGFloat, height: CGFloat) {
        let current = selectionRect ?? CGRect(x: bounds.midX - width * 0.5, y: bounds.midY - height * 0.5, width: width, height: height)
        let updated = CGRect(
            x: min(max(current.minX, 0), max(0, bounds.width - width)),
            y: min(max(current.maxY - height, 0), max(0, bounds.height - height)),
            width: min(width, bounds.width),
            height: min(height, bounds.height)
        )
        selectionRect = updated
        needsDisplay = true
        notifyResidentSelection()
        syncFloatingPointerOverlays()
    }

    private func notifyResidentSelection() {
        guard keepSelectionResidentOnMouseUp else { return }
        if let r = selectionRect, r.width >= 4 && r.height >= 4 {
            onResidentSelectionUpdated?(CGRect(x: screenOrigin.x + r.minX, y: screenOrigin.y + r.minY, width: r.width, height: r.height))
        } else {
            onResidentSelectionUpdated?(nil)
        }
    }

    private func hitTestResidentResizeHandle(at pt: CGPoint, rect: CGRect) -> CanvasResizeHandle? {
        // Note: Cocoa NSView coordinates have bottom-left origin (`minY` = bottom, `maxY` = top)
        let handles: [(CanvasResizeHandle, CGPoint)] = [
            (.topLeft, CGPoint(x: rect.minX, y: rect.maxY)),
            (.top, CGPoint(x: rect.midX, y: rect.maxY)),
            (.topRight, CGPoint(x: rect.maxX, y: rect.maxY)),
            (.right, CGPoint(x: rect.maxX, y: rect.midY)),
            (.bottomRight, CGPoint(x: rect.maxX, y: rect.minY)),
            (.bottom, CGPoint(x: rect.midX, y: rect.minY)),
            (.bottomLeft, CGPoint(x: rect.minX, y: rect.minY)),
            (.left, CGPoint(x: rect.minX, y: rect.midY))
        ]
        for (h, hPt) in handles {
            if hypot(pt.x - hPt.x, pt.y - hPt.y) <= 10.5 {
                return h
            }
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        isCursorInside = true
        let pt = convert(event.locationInWindow, from: nil)
        cursorPoint = pt

        if mode == .window {
            updateHoveredWindow()
            if let win = hoveredWindow {
                let omitShadow = event.modifierFlags.contains(.option)
                onWindowClicked?(win, omitShadow)
            }
            return
        }

        if mode == .fullscreen {
            onSelectionConfirmed?(CGRect(origin: screenOrigin, size: bounds.size))
            return
        }

        // In ⌘⇧5 All-in-One resident mode, check dimension badge click, 8 resize handles, or interior drag!
        if keepSelectionResidentOnMouseUp, let existing = selectionRect, existing.width >= 4, existing.height >= 4 {
            if let badge = lastDimensionBadgeRect, badge.insetBy(dx: -4, dy: -4).contains(pt) {
                let globalRect = CGRect(x: screenOrigin.x + existing.minX, y: screenOrigin.y + existing.minY, width: existing.width, height: existing.height)
                onRequestCustomSizeInput?(globalRect)
                return
            }
            if let handle = hitTestResidentResizeHandle(at: pt, rect: existing) {
                activeResizeHandle = (handle, existing)
                return
            }
            if existing.contains(pt) {
                if event.clickCount == 2 {
                    onSelectionConfirmed?(CGRect(x: screenOrigin.x + existing.minX, y: screenOrigin.y + existing.minY, width: existing.width, height: existing.height))
                    return
                }
                isMovingResidentSelection = true
                dragAnchor = pt
                return
            }
        }

        activeResizeHandle = nil
        isMovingResidentSelection = false
        dragAnchor = pt
        isDraggingSelection = true
        selectionRect = CGRect(origin: pt, size: .zero)
        onResidentSelectionUpdated?(nil)
        invalidateInteractiveRegions()
        syncFloatingPointerOverlays()
    }

    override func mouseDragged(with event: NSEvent) {
        isCursorInside = true
        let pt = convert(event.locationInWindow, from: nil)
        let delta = CGSize(width: pt.x - cursorPoint.x, height: pt.y - cursorPoint.y)
        cursorPoint = pt
        defer { syncFloatingPointerOverlays() }

        // 1. 8-handle resize of resident ⌘⇧5 selection (Cocoa bottom-left Y coordinates)
        if let (handle, initRect) = activeResizeHandle {
            var minX = initRect.minX, maxX = initRect.maxX
            var minY = initRect.minY, maxY = initRect.maxY
            switch handle {
            case .topLeft:     minX = min(pt.x, maxX - 8); maxY = max(pt.y, minY + 8)
            case .top:         maxY = max(pt.y, minY + 8)
            case .topRight:    maxX = max(pt.x, minX + 8); maxY = max(pt.y, minY + 8)
            case .right:       maxX = max(pt.x, minX + 8)
            case .bottomRight: maxX = max(pt.x, minX + 8); minY = min(pt.y, maxY - 8)
            case .bottom:      minY = min(pt.y, maxY - 8)
            case .bottomLeft:  minX = min(pt.x, maxX - 8); minY = min(pt.y, maxY - 8)
            case .left:        minX = min(pt.x, maxX - 8)
            }
            selectionRect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).intersection(bounds)
            notifyResidentSelection()
            invalidateInteractiveRegions()
            return
        }

        // 2. Interior reposition of resident ⌘⇧5 selection
        if isMovingResidentSelection, let current = selectionRect {
            let newX = min(max(current.minX + delta.width, 0), max(0, bounds.width - current.width))
            let newY = min(max(current.minY + delta.height, 0), max(0, bounds.height - current.height))
            selectionRect = CGRect(x: newX, y: newY, width: current.width, height: current.height)
            notifyResidentSelection()
            invalidateInteractiveRegions()
            return
        }

        guard isDraggingSelection, let anchor = dragAnchor else { return }

        if isSpacebarPanning, let current = selectionRect {
            let moved = current.offsetBy(dx: delta.width, dy: delta.height)
            selectionRect = moved
            dragAnchor = CGPoint(x: anchor.x + delta.width, y: anchor.y + delta.height)
            invalidateInteractiveRegions()
            return
        }

        selectionRect = freeDragRect(anchor: anchor, to: pt, modifiers: event.modifierFlags)
        invalidateInteractiveRegions()
    }

    override func mouseUp(with event: NSEvent) {
        defer { syncFloatingPointerOverlays() }
        if activeResizeHandle != nil || isMovingResidentSelection {
            activeResizeHandle = nil
            isMovingResidentSelection = false
            notifyResidentSelection()
            invalidateInteractiveRegions()
            return
        }

        guard isDraggingSelection else { return }
        isDraggingSelection = false
        if !isSpacebarPanning, let anchor = dragAnchor {
            let upPt = convert(event.locationInWindow, from: nil)
            cursorPoint = upPt
            selectionRect = freeDragRect(anchor: anchor, to: upPt, modifiers: event.modifierFlags)
        }
        guard let rect = selectionRect, rect.width >= 4 && rect.height >= 4 else {
            selectionRect = nil
            onResidentSelectionUpdated?(nil)
            invalidateInteractiveRegions()
            return
        }

        // ADR-20 Split:
        // • ⌘⇧5 All-in-One (`keepSelectionResidentOnMouseUp == true`): keep selection resident with 8 white handles + adjacent action bar!
        // • Direct single-mode hotkeys (`keepSelectionResidentOnMouseUp == false`): fire instant capture on mouseUp!
        if keepSelectionResidentOnMouseUp {
            notifyResidentSelection()
            invalidateInteractiveRegions()
            return
        }

        if !event.modifierFlags.contains(.control) {
            let globalCocoa = CGRect(
                x: screenOrigin.x + rect.minX,
                y: screenOrigin.y + rect.minY,
                width: rect.width,
                height: rect.height
            )
            onSelectionConfirmed?(globalCocoa)
        }
    }

    override func keyDown(with event: NSEvent) {
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10.0 : 1.0
        switch Int(event.keyCode) {
        case kVK_Escape:
            onCancel?()
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if let rect = selectionRect, rect.width >= 2, rect.height >= 2 {
                let globalCocoa = CGRect(x: screenOrigin.x + rect.minX, y: screenOrigin.y + rect.minY, width: rect.width, height: rect.height)
                onSelectionConfirmed?(globalCocoa)
            }
        case kVK_Space:
            if isDraggingSelection {
                isSpacebarPanning = true
            } else {
                onModeToggleSpacebar?()
                if mode == .window { updateHoveredWindow() }
                needsDisplay = true
            }
        case kVK_ANSI_C:
            // Eyedropper quick HEX copy
            let hex = samplePixelColor(atLocalPoint: cursorPoint).hexString
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(hex, forType: .string)
            copiedColorToast = LocalizationManager.shared.tr(.hudColorCopiedFormat, hex)
            syncFloatingPointerOverlays()
        case kVK_LeftArrow:
            nudgeSelectionOrCursor(dx: -step, dy: 0)
        case kVK_RightArrow:
            nudgeSelectionOrCursor(dx: step, dy: 0)
        case kVK_UpArrow:
            nudgeSelectionOrCursor(dx: 0, dy: step)
        case kVK_DownArrow:
            nudgeSelectionOrCursor(dx: 0, dy: -step)
        default:
            break
        }
    }

    override func keyUp(with event: NSEvent) {
        if Int(event.keyCode) == kVK_Space {
            isSpacebarPanning = false
        }
    }

    private func nudgeSelectionOrCursor(dx: CGFloat, dy: CGFloat) {
        if let rect = selectionRect {
            selectionRect = rect.offsetBy(dx: dx, dy: dy).intersection(bounds)
            notifyResidentSelection()
        } else {
            cursorPoint = CGPoint(
                x: min(max(cursorPoint.x + dx, 0), bounds.width - 1),
                y: min(max(cursorPoint.y + dy, 0), bounds.height - 1)
            )
            CGWarpMouseCursorPosition(CGPoint(
                x: screenOrigin.x + cursorPoint.x,
                y: primaryScreenHeight - (screenOrigin.y + cursorPoint.y)
            ))
        }
        needsDisplay = true
        syncFloatingPointerOverlays()
    }

    private func updateHoveredWindow() {
        let globalCocoa = CGPoint(x: screenOrigin.x + cursorPoint.x, y: screenOrigin.y + cursorPoint.y)
        let quartzPt = CGPoint(x: globalCocoa.x, y: primaryScreenHeight - globalCocoa.y)
        hoveredWindow = windowCandidates.first(where: { $0.frameInQuartzScreen.contains(quartzPt) })
    }

    // MARK: - Rendering (Frozen Backdrop + Dimming + Window Highlight + Crosshair + Magnifier)

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 1. Dimmed overlay mask + Window Blue Highlight or 8-Handle Area Selection
        // (Frozen screen backdrop is GPU-composited in `FrozenBackdropView` below this transparent layer.)
        var highlightRect: CGRect? = nil
        if mode == .window, let win = hoveredWindow {
            let cocoaGlobal = ScreenSnapshotService.quartzToCocoaRect(win.frameInQuartzScreen, primaryScreenHeight: primaryScreenHeight)
            highlightRect = cocoaGlobal.offsetBy(dx: -screenOrigin.x, dy: -screenOrigin.y).intersection(bounds)
        } else if let sel = selectionRect, sel.width > 1, sel.height > 1 {
            highlightRect = sel
        }

        ctx.saveGState()
        ctx.setFillColor(CGColor(srgbRed: 0.03, green: 0.04, blue: 0.06, alpha: 0.42))
        if let hr = highlightRect {
            let path = CGMutablePath()
            path.addRect(bounds)
            if mode == .window {
                path.addRoundedRect(in: hr, cornerWidth: min(11, hr.width * 0.5), cornerHeight: min(11, hr.height * 0.5))
            } else {
                path.addRect(hr)
            }
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)

            if mode == .window, let win = hoveredWindow {
                drawWindowHoverOverlay(for: win, inRect: hr, ctx: ctx)
            } else {
                ctx.setStrokeColor(CGColor(srgbRed: 0.22, green: 0.64, blue: 1.0, alpha: 0.98))
                ctx.setLineWidth(1.8)
                ctx.stroke(hr)

                if keepSelectionResidentOnMouseUp && !isDraggingSelection {
                    drawResidentSelectionWhiteHandles(for: hr, in: ctx)
                }
                drawDimensionBadge(for: hr, in: ctx)
            }
        } else {
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        // 3. Top Hint Pill (Crosshair & Magnifier are rendered by dedicated GPU subviews above)
        drawTopHintPill()
        lastDynamicRects = currentDynamicRects()
    }

    /// Translucent sky-blue rounded window highlight + centered 64x64 high-res App Icon + metadata badge.
    private func drawWindowHoverOverlay(for win: WindowCandidate, inRect hr: CGRect, ctx: CGContext) {
        let cr = min(11.0, min(hr.width, hr.height) * 0.5)
        let rounded = CGPath(roundedRect: hr, cornerWidth: cr, cornerHeight: cr, transform: nil)

        ctx.saveGState()
        ctx.setFillColor(CGColor(srgbRed: 0.10, green: 0.55, blue: 1.0, alpha: 0.27))
        ctx.addPath(rounded)
        ctx.fillPath()

        ctx.setStrokeColor(CGColor(srgbRed: 0.22, green: 0.68, blue: 1.0, alpha: 0.98))
        ctx.setLineWidth(2.5)
        ctx.addPath(rounded)
        ctx.strokePath()

        if hr.width >= 96 && hr.height >= 96 {
            let iconSize: CGFloat = 64
            let pedestalSize: CGFloat = 82
            let pedRect = CGRect(
                x: hr.midX - pedestalSize * 0.5,
                y: hr.midY - pedestalSize * 0.5 + 10,
                width: pedestalSize,
                height: pedestalSize
            )
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 14, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.36))
            ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.09, blue: 0.13, alpha: 0.76))
            ctx.addPath(CGPath(roundedRect: pedRect, cornerWidth: 20, cornerHeight: 20, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()

            if let appIcon = resolveAppIcon(for: win.pid) {
                let iconRect = CGRect(
                    x: hr.midX - iconSize * 0.5,
                    y: pedRect.midY - iconSize * 0.5,
                    width: iconSize,
                    height: iconSize
                )
                appIcon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }

            var metaText = "\(win.appName)  ·  \(Int(round(hr.width))) × \(Int(round(hr.height)))"
            if isOptionKeyHeld {
                metaText += "  ·  \(LocalizationManager.shared.tr(.hudOmitShadowBadge))"
            }
            let attrStr = NSAttributedString(string: metaText, attributes: OverlayTextStyle.windowMeta)
            let sz = attrStr.size()
            let pillW = sz.width + 22
            let pillH: CGFloat = 26
            let pillRect = CGRect(x: hr.midX - pillW * 0.5, y: pedRect.minY - pillH - 10, width: pillW, height: pillH)
            ctx.setFillColor(CGColor(srgbRed: 0.06, green: 0.08, blue: 0.12, alpha: 0.88))
            ctx.addPath(CGPath(roundedRect: pillRect, cornerWidth: 13, cornerHeight: 13, transform: nil))
            ctx.fillPath()
            attrStr.draw(at: CGPoint(x: pillRect.minX + 11, y: pillRect.minY + (pillH - sz.height) * 0.5))
        } else {
            drawDimensionBadge(for: hr, in: ctx)
        }
        ctx.restoreGState()
    }

    private func resolveAppIcon(for pid: pid_t) -> NSImage? {
        if let cached = appIconCache[pid] { return cached }
        if let icon = NSRunningApplication(processIdentifier: pid)?.icon {
            appIconCache[pid] = icon
            return icon
        }
        return nil
    }

    private func drawResidentSelectionWhiteHandles(for rect: CGRect, in ctx: CGContext) {
        let pts: [CGPoint] = [
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.midX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.midY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.midX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.midY)
        ]
        ctx.saveGState()
        for pt in pts {
            let r: CGFloat = 5.4
            let circle = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.fillEllipse(in: circle)
            ctx.restoreGState()
            ctx.setStrokeColor(CGColor(srgbRed: 0.14, green: 0.58, blue: 1.0, alpha: 1))
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: circle)
        }
        ctx.restoreGState()
    }

    private func drawDimensionBadge(for rect: CGRect, in ctx: CGContext) {
        let label: String
        if mode == .window, let win = hoveredWindow {
            label = "\(win.appName) · \(Int(rect.width)) × \(Int(rect.height))"
        } else {
            let pxW = Int(round(rect.width * snapshot.backingScale))
            let pxH = Int(round(rect.height * snapshot.backingScale))
            label = "\(Int(round(rect.width))) × \(Int(round(rect.height))) pt  (\(pxW)×\(pxH) px)"
        }
        let str = NSAttributedString(string: label, attributes: OverlayTextStyle.badge)
        let size = str.size()
        let pillW = size.width + 18
        let pillH: CGFloat = 24
        let pillX = min(max(rect.minX, 8), bounds.width - pillW - 8)
        let pillY = rect.minY > 36 ? (rect.minY - pillH - 8) : (rect.maxY + 8)
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        lastDimensionBadgeRect = pillRect

        let path = CGPath(roundedRect: pillRect, cornerWidth: 7, cornerHeight: 7, transform: nil)
        ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.88))
        ctx.addPath(path)
        ctx.fillPath()
        str.draw(at: CGPoint(x: pillRect.minX + 9, y: pillRect.minY + (pillH - size.height) * 0.5))
    }

    private func drawTopHintPill() {
        let hint = LocalizationManager.shared.tr(mode == .window ? .hudWindowHint : .hudSelectionHint)
        let str = NSAttributedString(string: hint, attributes: OverlayTextStyle.hint)
        let sz = str.size()
        let rect = CGRect(x: bounds.midX - (sz.width + 28) * 0.5, y: bounds.height - 52, width: sz.width + 28, height: 28)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.84))
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 14, cornerHeight: 14, transform: nil))
        ctx.fillPath()
        str.draw(at: CGPoint(x: rect.minX + 14, y: rect.minY + (28 - sz.height) * 0.5))
    }

    private func samplePixelColor(atLocalPoint pt: CGPoint) -> RGBAColor {
        let imgW = snapshot.image.width
        let imgH = snapshot.image.height
        guard imgW > 0, imgH > 0 else { return .white }
        let pxX = min(max(Int(pt.x * snapshot.backingScale), 0), imgW - 1)
        let pxY = min(max(Int((bounds.height - pt.y) * snapshot.backingScale), 0), imgH - 1)
        guard let pixelImg = snapshot.image.cropping(to: CGRect(x: pxX, y: pxY, width: 1, height: 1)) else {
            return .white
        }
        var rgba = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(
            data: &rgba,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: Self.samplerColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return .white
        }
        ctx.draw(pixelImg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return RGBAColor(
            r: Double(rgba[0]) / 255.0,
            g: Double(rgba[1]) / 255.0,
            b: Double(rgba[2]) / 255.0,
            a: 1.0
        )
    }
}

// MARK: - SwiftUI All-in-One Floating Toolbar & Self-Timer Pill

private struct AllInOneToolbarView: View {
    @ObservedObject var session: InteractiveCaptureSession
    let onTriggerTimer: (Int) -> Void
    let onClose: () -> Void
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        let _ = l10n.revision
        let hasPrevRect = (settings.lastCaptureRect != nil)

        HStack(spacing: 8) {
            modeButton(.area, icon: "viewfinder", title: l10n.tr(.hudModeArea), tip: l10n.tr(.menuCaptureArea))
            modeButton(.window, icon: "macwindow", title: l10n.tr(.hudModeWindow), tip: l10n.tr(.menuCaptureWindow), shortcut: "Space")
            modeButton(.fullscreen, icon: "rectangle.inset.filled", title: l10n.tr(.hudModeFullscreen), tip: l10n.tr(.menuCaptureFullscreen))

            Button {
                session.capturePreviousAreaImmediate()
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: "arrow.clockwise.circle").font(.system(size: 14, weight: .semibold))
                    Text(l10n.tr(.hudModePreviousArea)).font(.system(size: 10, weight: .medium)).lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .foregroundStyle(hasPrevRect ? Color.primary : Color.secondary.opacity(0.45))
                .contentShape(RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
            .disabled(!hasPrevRect)
            .lshotTooltip(l10n.tr(.menuCapturePreviousArea))

            Divider().frame(height: 28)

            Menu {
                ForEach(AspectRatioPreset.allCases) { preset in
                    Button(preset == .auto ? l10n.tr(.hudAspectFree) : preset.rawValue) {
                        session.lockedAspectRatio = preset
                    }
                }
            } label: {
                Label(session.lockedAspectRatio == .auto ? l10n.tr(.hudAspectFree) : session.lockedAspectRatio.rawValue, systemImage: "aspectratio")
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .frame(width: aspectMenuSlotWidth)
            .lshotTooltip(l10n.tr(.bgAspectRatio))

            Menu {
                ForEach([3, 5, 10], id: \.self) { sec in
                    Button(l10n.tr(.timerSecondsFormat, sec)) {
                        onTriggerTimer(sec)
                    }
                }
            } label: {
                Label(l10n.tr(.hudModeTimer), systemImage: "timer")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .lshotTooltip(l10n.tr(.menuSelfTimer))

            Button {
                session.toggleIncludeCursorDuringSession()
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: settings.includeCursorInScreenshots ? "cursorarrow.click.2" : "cursorarrow")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(l10n.tr(.hudIncludeCursor))
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    settings.includeCursorInScreenshots ? Color.accentColor.opacity(0.22) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 9)
                )
                .foregroundStyle(settings.includeCursorInScreenshots ? Color.accentColor : Color.primary)
                .contentShape(RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
            .lshotTooltip(l10n.tr(.hudIncludeCursor))

            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .lshotTooltip(l10n.tr(.actionCancel), shortcut: "Esc")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
    }

    /// Reserves a constant horizontal slot equal to the widest aspect-ratio label in the active language
    /// so switching between Free (`自由`) and `16:9` / `1:1` never alters the bottom toolbar capsule width.
    private var aspectMenuSlotWidth: CGFloat {
        InteractiveCaptureSession.aspectMenuSlotWidth(freeLabel: l10n.tr(.hudAspectFree))
    }

    private func modeButton(
        _ mode: InteractiveCaptureMode,
        icon: String,
        title: String,
        tip: String,
        shortcut: String? = nil
    ) -> some View {
        let active = (session.currentMode == mode)
        return Button {
            session.selectModeFromToolbar(mode)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 14, weight: .semibold))
                Text(title).font(.system(size: 10, weight: .medium)).lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(active ? Color.accentColor.opacity(0.88) : Color.clear, in: RoundedRectangle(cornerRadius: 9))
            .foregroundStyle(active ? Color.white : Color.primary)
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .lshotTooltip(tip, shortcut: shortcut)
    }
}

private struct TimerCountdownPillView: View {
    let seconds: Int
    let onCancel: () -> Void
    @ObservedObject private var l10n = LocalizationManager.shared

    var body: some View {
        let _ = l10n.revision
        HStack(spacing: 10) {
            Image(systemName: "timer")
                .foregroundStyle(.orange)
                .font(.system(size: 15, weight: .bold))
            Text(l10n.tr(.timerCountdownFormat, seconds))
                .font(.system(size: 12.5, weight: .semibold))
                .monospacedDigit()
            Spacer(minLength: 4)
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
    }
}

private struct ResidentSelectionActionBarView: View {
    @ObservedObject var session: InteractiveCaptureSession
    let onConfirmPrimary: () -> Void
    let onAnnotate: () -> Void
    let onPin: () -> Void
    let onScroll: () -> Void
    let onRecordVideo: () -> Void
    let onRecordGIF: () -> Void
    let onOCR: () -> Void
    let onTranslate: () -> Void
    let onCustomSize: () -> Void
    @ObservedObject private var l10n = LocalizationManager.shared

    var body: some View {
        let _ = l10n.revision
        let primaryTitle = l10n.tr(session.currentMode.confirmActionTitleKey)
        let primarySymbol = session.currentMode.confirmActionSymbol

        HStack(spacing: 6) {
            Button(action: onConfirmPrimary) {
                Label(primaryTitle, systemImage: primarySymbol)
                    .font(.system(size: 11.5, weight: .bold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .lshotTooltip(primaryTitle, shortcut: "↩")

            actionIcon("pencil.tip.crop.circle", tip: l10n.tr(.actionAnnotate), action: onAnnotate)
            actionIcon("pin.fill", tip: l10n.tr(.actionPin), action: onPin)
            actionIcon("arrow.up.and.down.square", active: session.currentMode == .scrolling, tip: l10n.tr(.menuScrollingCapture), action: onScroll)
            actionIcon("record.circle", active: session.currentMode == .record, tip: l10n.tr(.menuRecordScreen), action: onRecordVideo)
            actionIcon("photo.stack", tip: l10n.tr(.menuRecordGIF), action: onRecordGIF)
            actionIcon("text.viewfinder", active: session.currentMode == .ocr, tip: l10n.tr(.menuCaptureTextOCR), action: onOCR)
            actionIcon("character.bubble", active: session.currentMode == .translate, tip: l10n.tr(.menuCaptureTranslate), action: onTranslate)

            Divider().frame(height: 18)

            actionIcon("ruler", tip: l10n.tr(.hudCustomSizePrompt), action: onCustomSize)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 1))
    }

    private func actionIcon(
        _ symbol: String,
        active: Bool = false,
        tip: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(active ? Color.accentColor : Color.primary)
                .frame(width: 28, height: 26)
                .background(
                    active ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .lshotTooltip(tip)
    }
}
