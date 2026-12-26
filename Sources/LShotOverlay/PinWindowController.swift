import Foundation
import AppKit
import SwiftUI
import LShotCore

/// Manages floating Pinned Screenshots (`Pin Screenshot` & `Pin from Clipboard`), supporting scroll/pinch zoom (20%~400%),
/// opacity slider (10%~100%), drop-shadow toggle, and Click-Through Ghost Mode for pixel-accurate UI overlay inspection.
@MainActor
public final class PinWindowManager {
    public static let shared = PinWindowManager()

    public private(set) var activePins: [PinFloatingPanel] = []
    private var flagsMonitor: Any?
    private var localFlagsMonitor: Any?

    public init() {
        flagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let optionDown = event.modifierFlags.contains(.option)
            Task { @MainActor in
                self?.handleOptionModifierChanged(isDown: optionDown)
            }
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let optionDown = event.modifierFlags.contains(.option)
            Task { @MainActor in
                self?.handleOptionModifierChanged(isDown: optionDown)
            }
            return event
        }
    }

    public func pinImage(_ cgImage: CGImage, backingScale: Double = 2.0, origin: CGPoint? = nil) {
        let panel = PinFloatingPanel(cgImage: cgImage, backingScale: backingScale, initialOrigin: origin) { [weak self] closedPanel in
            self?.activePins.removeAll { $0 === closedPanel }
        }
        activePins.append(panel)
        panel.orderFrontRegardless()
    }

    @discardableResult
    public func pinFromClipboard() -> Bool {
        let pb = NSPasteboard.general
        if let data = pb.data(forType: .png) ?? pb.data(forType: .tiff),
           let nsImg = NSImage(data: data),
           let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let scale = NSScreen.main?.backingScaleFactor ?? 2.0
            pinImage(cg, backingScale: Double(scale))
            return true
        }
        return false
    }

    public func unlockAllGhostPins() {
        for p in activePins {
            p.setGhostClickThrough(false)
        }
    }

    private func handleOptionModifierChanged(isDown: Bool) {
        for pin in activePins where pin.isGhostLocked {
            // Holding Option temporarily restores mouse interaction over locked ghost pins
            pin.ignoresMouseEvents = !isDown
        }
    }
}

@MainActor
public final class PinFloatingPanel: NSPanel {
    public let cgImage: CGImage
    public let backingScale: Double
    public private(set) var isGhostLocked: Bool = false
    public private(set) var pinOpacity: Double = 1.0
    public private(set) var zoomScale: Double = 1.0

    private let baseLogicalSize: CGSize
    private let onCloseCallback: (PinFloatingPanel) -> Void
    private var hudView: NSHostingView<PinOverlayContentView>!

    init(
        cgImage: CGImage,
        backingScale: Double,
        initialOrigin: CGPoint?,
        onClose: @escaping (PinFloatingPanel) -> Void
    ) {
        self.cgImage = cgImage
        self.backingScale = max(backingScale, 1.0)
        let logicalW = max(120, CGFloat(cgImage.width) / CGFloat(self.backingScale))
        let logicalH = max(80, CGFloat(cgImage.height) / CGFloat(self.backingScale))
        self.baseLogicalSize = CGSize(width: logicalW, height: logicalH)
        self.onCloseCallback = onClose

        let screen = NSScreen.main ?? NSScreen.screens.first!
        let startOrigin = initialOrigin ?? CGPoint(
            x: screen.visibleFrame.midX - logicalW * 0.5,
            y: screen.visibleFrame.midY - logicalH * 0.5
        )
        let rect = CGRect(origin: startOrigin, size: CGSize(width: logicalW, height: logicalH))

        super.init(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = .statusBar
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovableByWindowBackground = true
        self.hidesOnDeactivate = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let nsImage = NSImage(cgImage: cgImage, size: baseLogicalSize)
        self.hudView = NSHostingView(rootView: PinOverlayContentView(
            image: nsImage,
            panel: self
        ))
        self.contentView = hudView
    }

    public func setGhostClickThrough(_ locked: Bool) {
        isGhostLocked = locked
        ignoresMouseEvents = locked
        if locked && pinOpacity > 0.85 {
            setPinOpacity(0.65)
        }
        refreshRootView()
    }

    public func setPinOpacity(_ value: Double) {
        pinOpacity = min(max(value, 0.12), 1.0)
        alphaValue = CGFloat(pinOpacity)
        refreshRootView()
    }

    public func adjustZoom(multiplier: Double) {
        let next = min(max(zoomScale * multiplier, 0.20), 4.0)
        zoomScale = next
        let newW = baseLogicalSize.width * CGFloat(next)
        let newH = baseLogicalSize.height * CGFloat(next)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let newFrame = CGRect(x: center.x - newW * 0.5, y: center.y - newH * 0.5, width: newW, height: newH)
        setFrame(newFrame, display: true, animate: false)
    }

    public func toggleShadow() {
        hasShadow.toggle()
        invalidateShadow()
    }

    public func closePin() {
        orderOut(nil)
        onCloseCallback(self)
    }

    override public func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > 0.1 {
            let factor = event.scrollingDeltaY > 0 ? 1.05 : 0.95
            adjustZoom(multiplier: factor)
        }
    }

    override public func magnify(with event: NSEvent) {
        adjustZoom(multiplier: 1.0 + Double(event.magnification))
    }

    private func refreshRootView() {
        let nsImage = NSImage(cgImage: cgImage, size: baseLogicalSize)
        hudView.rootView = PinOverlayContentView(image: nsImage, panel: self)
    }
}

private struct PinOverlayContentView: View {
    let image: NSImage
    let panel: PinFloatingPanel
    @State private var isHovering = false
    @ObservedObject private var l10n = LocalizationManager.shared

    var body: some View {
        let _ = l10n.revision
        ZStack(alignment: .top) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(panel.isGhostLocked ? Color.cyan.opacity(0.75) : Color.white.opacity(0.28), lineWidth: 1.5)
                )

            if isHovering {
                HStack(spacing: 8) {
                    Image(systemName: "sun.min")
                        .font(.system(size: 11))
                    Slider(
                        value: Binding(
                            get: { panel.pinOpacity },
                            set: { panel.setPinOpacity($0) }
                        ),
                        in: 0.15...1.0
                    )
                    .frame(width: 76)
                    .help(l10n.tr(.pinOpacityLabel))

                    Button {
                        panel.setGhostClickThrough(!panel.isGhostLocked)
                    } label: {
                        Image(systemName: panel.isGhostLocked ? "hand.point.up.braille.fill" : "lock.open")
                            .foregroundStyle(panel.isGhostLocked ? .cyan : .primary)
                    }
                    .buttonStyle(.plain)
                    .help(panel.isGhostLocked ? l10n.tr(.pinUnlockHint) : l10n.tr(.pinLockClickThrough))

                    Button {
                        panel.toggleShadow()
                    } label: {
                        Image(systemName: "square.2.layers.3d")
                    }
                    .buttonStyle(.plain)
                    .help(l10n.tr(.pinToggleShadow))

                    Button {
                        ClipboardSyncBus.shared.copyImageToClipboard(panel.cgImage, backingScale: panel.backingScale)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.plain)
                    .help(l10n.tr(.actionCopy))

                    Button {
                        panel.closePin()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .help(l10n.tr(.actionClose))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.top, 8)
            }
        }
        .onHover { hovering in
            isHovering = hovering
        }
    }
}
