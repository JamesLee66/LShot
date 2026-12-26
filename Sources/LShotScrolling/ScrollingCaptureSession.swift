import Foundation
import Combine
import AppKit
import SwiftUI
import PDFKit
import ApplicationServices
import LShotCore
import LShotGraphics
import LShotCapture

/// Interactive Vertical & Horizontal Scrolling Capture controller supporting both Manual Trackpad scrolling
/// and synthetic pixel-wheel Auto-Scroll (`CGEvent`), live stitched strip preview, and multi-page PDF / print export.
@MainActor
public final class ScrollingCaptureSession: ObservableObject {
    public static let shared = ScrollingCaptureSession()

    @Published public private(set) var isCapturing: Bool = false
    @Published public var axis: TiledStripBuffer.Axis = .vertical {
        didSet {
            if oldValue != axis && isCapturing {
                restartEngineWithAxis(axis)
            }
        }
    }
    @Published public private(set) var isAutoScrolling: Bool = false
    @Published public var scrollSpeed: Double = 1.0 // 0.4 ... 2.5
    @Published public private(set) var stitchedWidth: Int = 0
    @Published public private(set) var stitchedHeight: Int = 0
    @Published public private(set) var stickyFiltered: Bool = false
    @Published public private(set) var tooFastWarning: Bool = false
    @Published public private(set) var livePreviewImage: NSImage?

    private var targetCocoaRect: CGRect = .zero
    private var backingScale: Double = 2.0
    private var engine = ScrollingStitchEngine(axis: .vertical)

    private var frameCaptureTimer: Timer?
    private var autoScrollTimer: Timer?
    private var borderWindow: NSWindow?
    private var controlPanel: NSPanel?
    private var onCompleteCallback: ((HistoryRecord) -> Void)?

    public init() {}

    public func startSession(
        cocoaRect: CGRect,
        backingScale: Double,
        onComplete: @escaping (HistoryRecord) -> Void
    ) {
        stopTimersAndWindows()
        self.targetCocoaRect = cocoaRect
        self.backingScale = backingScale
        self.axis = .vertical
        self.engine = ScrollingStitchEngine(axis: .vertical)
        self.isCapturing = true
        self.isAutoScrolling = false
        self.onCompleteCallback = onComplete

        presentTargetFrameBorder(around: cocoaRect)
        presentControlSidebar(near: cocoaRect)

        // Start 24fps live viewport frame ingestion
        frameCaptureTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.captureAndIngestStep()
            }
        }
    }

    public func toggleAutoScroll() {
        if isAutoScrolling {
            stopAutoScroll()
        } else {
            startAutoScroll()
        }
    }

    public func finishAndSaveSingleImage() {
        guard isCapturing else { return }
        stopAutoScroll()
        frameCaptureTimer?.invalidate()
        frameCaptureTimer = nil

        let buffer = engine.finalize()
        guard let fullImage = buffer.assembleFullImage() else {
            cancelSession()
            return
        }

        let manifest = CaptureManifest(
            kind: .scrolling,
            backingScaleFactor: backingScale,
            pixelWidth: fullImage.width,
            pixelHeight: fullImage.height,
            isTiledScrolling: buffer.tiles.count > 1
        )

        if let rec = try? BundleStore.shared.createImageBundle(
            manifest: manifest,
            compositeImage: fullImage,
            tiles: buffer.tiles.count > 1 ? buffer.tiles : []
        ) {
            HistoryManager.shared.registerRecord(rec)
            if AppSettings.shared.autoCopyToClipboard {
                ClipboardSyncBus.shared.copyImageToClipboard(fullImage, backingScale: backingScale, captureID: rec.id)
            }
            SoundEffectsPlayer.play(.shutter)
            let cb = onCompleteCallback
            stopTimersAndWindows()
            cb?(rec)
        } else {
            cancelSession()
        }
    }

    public func exportMultiPagePDF() {
        stopAutoScroll()
        let buffer = engine.finalize()
        guard let pdfData = try? buffer.exportMultiPagePDF() else { return }
        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = FilenameTemplateEngine.formatFilename(
            template: AppSettings.shared.filenameTemplate,
            kind: .scrolling,
            backingScale: backingScale,
            keepRetina2xTag: false,
            fileExtension: "pdf"
        )
        if savePanel.runModal() == .OK, let url = savePanel.url {
            try? pdfData.write(to: url, options: .atomic)
        }
    }

    public func printMultiPage() {
        stopAutoScroll()
        let buffer = engine.finalize()
        guard let pdfData = try? buffer.exportMultiPagePDF(),
              let pdfDoc = PDFDocument(data: pdfData) else { return }
        let printInfo = NSPrintInfo.shared
        printInfo.verticalPagination = .automatic
        if let op = pdfDoc.printOperation(for: printInfo, scalingMode: .pageScaleToFit, autoRotate: true) {
            op.run()
        }
    }

    public func cancelSession() {
        stopTimersAndWindows()
    }

    // MARK: - Frame Ingestion & Synthetic Auto-Scroll

    private func restartEngineWithAxis(_ newAxis: TiledStripBuffer.Axis) {
        stopAutoScroll()
        engine = ScrollingStitchEngine(axis: newAxis)
        stitchedWidth = 0
        stitchedHeight = 0
        stickyFiltered = false
        tooFastWarning = false
        livePreviewImage = nil
    }

    private func captureAndIngestStep() async {
        guard isCapturing else { return }
        guard let (frame, _) = try? await ScreenSnapshotService.shared.captureRegion(
            cocoaRect: targetCocoaRect,
            fromSnapshots: nil,
            includeCursor: false
        ) else { return }

        let added = engine.ingestFrame(frame)
        if added > 0 {
            stitchedWidth = engine.buffer.totalPixelWidth
            stitchedHeight = engine.buffer.totalPixelHeight
            stickyFiltered = engine.hasFilteredStickyMargins
            tooFastWarning = engine.isScrollingTooFastWarning
            if let assembled = engine.buffer.assembleFullImage() {
                livePreviewImage = NSImage(
                    cgImage: assembled,
                    size: NSSize(width: Double(assembled.width) / backingScale, height: Double(assembled.height) / backingScale)
                )
            }
        }

        // Auto-stop when bottom/end is reached during Auto-Scroll
        if isAutoScrolling && engine.frameCount > 3 && engine.consecutiveZeroMotionFrames >= 18 {
            stopAutoScroll()
        }
    }

    private func startAutoScroll() {
        guard AXIsProcessTrusted() else {
            isAutoScrolling = false
            Task { @MainActor [weak self] in
                _ = await PermissionGate.ensure(.accessibility)
                PermissionGate.waitForGrant(.accessibility) { [weak self] in
                    guard let self, self.isCapturing else { return }
                    self.startAutoScroll()
                }
            }
            return
        }
        isAutoScrolling = true
        let primaryH = ScreenSnapshotService.primaryScreenHeight
        let targetCenterQuartz = CGPoint(
            x: targetCocoaRect.midX,
            y: primaryH - targetCocoaRect.midY
        )

        autoScrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isAutoScrolling else { return }
                let pxStep = Int32(round(-9.0 * self.scrollSpeed))
                let wheel1: Int32 = (self.axis == .vertical) ? pxStep : 0
                let wheel2: Int32 = (self.axis == .horizontal) ? pxStep : 0
                if let ev = CGEvent(
                    scrollWheelEvent2Source: nil,
                    units: .pixel,
                    wheelCount: 2,
                    wheel1: wheel1,
                    wheel2: wheel2,
                    wheel3: 0
                ) {
                    ev.location = targetCenterQuartz
                    ev.post(tap: .cghidEventTap)
                }
            }
        }
    }

    private func stopAutoScroll() {
        isAutoScrolling = false
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
    }

    private func presentTargetFrameBorder(around rect: CGRect) {
        let padded = rect.insetBy(dx: -4, dy: -4)
        let win = NSWindow(contentRect: padded, styleMask: [.borderless], backing: .buffered, defer: false)
        win.level = .floating
        win.isOpaque = false
        win.backgroundColor = .clear
        win.ignoresMouseEvents = true
        win.hasShadow = false
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.contentView = NSHostingView(rootView: RoundedRectangle(cornerRadius: 6)
            .strokeBorder(style: StrokeStyle(lineWidth: 2.5, dash: [7, 4]))
            .foregroundStyle(Color.cyan))
        win.orderFrontRegardless()
        self.borderWindow = win
    }

    private func presentControlSidebar(near rect: CGRect) {
        let screen = NSScreen.main ?? NSScreen.screens.first!
        let panelW: CGFloat = 250
        let panelH: CGFloat = 390
        var originX = rect.maxX + 16
        if originX + panelW > screen.visibleFrame.maxX {
            originX = max(screen.visibleFrame.minX + 12, rect.minX - panelW - 16)
        }
        let originY = min(max(rect.midY - panelH * 0.5, screen.visibleFrame.minY + 20), screen.visibleFrame.maxY - panelH - 20)

        let panel = NSPanel(
            contentRect: CGRect(x: originX, y: originY, width: panelW, height: panelH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: ScrollingHUDControlView(session: self))
        panel.orderFrontRegardless()
        self.controlPanel = panel
    }

    private func stopTimersAndWindows() {
        stopAutoScroll()
        frameCaptureTimer?.invalidate()
        frameCaptureTimer = nil
        borderWindow?.orderOut(nil)
        borderWindow = nil
        controlPanel?.orderOut(nil)
        controlPanel = nil
        isCapturing = false
        onCompleteCallback = nil
    }
}

private struct ScrollingHUDControlView: View {
    @ObservedObject var session: ScrollingCaptureSession
    @ObservedObject private var l10n = LocalizationManager.shared

    var body: some View {
        let _ = l10n.revision
        VStack(spacing: 10) {
            Picker("", selection: $session.axis) {
                Text(l10n.tr(.scrollDirectionVertical)).tag(TiledStripBuffer.Axis.vertical)
                Text(l10n.tr(.scrollDirectionHorizontal)).tag(TiledStripBuffer.Axis.horizontal)
            }
            .pickerStyle(.segmented)

            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.black.opacity(0.30))
                if let img = session.livePreviewImage {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .padding(6)
                } else {
                    Text(l10n.tr(.scrollManualModeHint))
                        .font(.caption)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .padding(12)
                }
            }
            .frame(height: 150)

            Text("\(session.stitchedWidth) × \(session.stitchedHeight) px")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))

            if session.stickyFiltered {
                Label(l10n.tr(.scrollStickyRemovedBadge), systemImage: "checkmark.seal.fill")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.green)
            }

            if session.tooFastWarning {
                Label(l10n.tr(.scrollWarningTooFast), systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.orange)
            }

            HStack {
                Text(l10n.tr(.scrollSpeedLabel)).font(.caption2)
                Slider(value: $session.scrollSpeed, in: 0.4...2.4)
            }

            Button {
                session.toggleAutoScroll()
            } label: {
                Label(
                    session.isAutoScrolling ? l10n.tr(.scrollStopAuto) : l10n.tr(.scrollStartAuto),
                    systemImage: session.isAutoScrolling ? "pause.circle.fill" : "arrow.down.circle.fill"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            HStack(spacing: 6) {
                Button(l10n.tr(.actionCancel)) {
                    session.cancelSession()
                }
                Button(l10n.tr(.scrollExportSingleImage)) {
                    session.finishAndSaveSingleImage()
                }
                .buttonStyle(.borderedProminent)
            }

            HStack(spacing: 8) {
                Button(l10n.tr(.scrollExportMultiPagePDF)) { session.exportMultiPagePDF() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10.5))
                Button(l10n.tr(.scrollPrintMultiPage)) { session.printMultiPage() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10.5))
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
    }
}
