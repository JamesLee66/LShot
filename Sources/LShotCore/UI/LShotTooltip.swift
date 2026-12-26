import AppKit
import SwiftUI

@MainActor
private struct TooltipBubbleView: View {
    let title: String
    let shortcut: String?

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.white)

            if let shortcut, !shortcut.isEmpty {
                Text(shortcut)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.85))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.white.opacity(0.18))
                    )
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color(white: 0.12).opacity(0.95))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.6)
        )
        .fixedSize()
    }
}

/// Manages a single non-activating floating tooltip bubble across all LShot windows and capture overlays,
/// dynamically elevating above high-level screen-capture panels (`screenSaverWindow` + N) when needed.
@MainActor
public final class TooltipCenter {
    public static let shared = TooltipCenter()

    private var panel: NSPanel?
    private var hostingView: NSHostingView<TooltipBubbleView>?
    private var pendingTask: Task<Void, Never>?
    private var isVisible = false
    private var lastHideTime: Date = .distantPast
    private var ownerID: ObjectIdentifier?
    private var currentHoverOwner: ObjectIdentifier?
    private var suppressedOwner: ObjectIdentifier?
    private var localMonitor: Any?

    private init() {}

    public func hoverBegan(owner: NSView, title: String, shortcut: String?, delayNanoseconds: UInt64 = 240_000_000) {
        guard !title.isEmpty else { return }
        installMonitorIfNeeded()
        let id = ObjectIdentifier(owner)
        currentHoverOwner = id
        if suppressedOwner == id { return }

        pendingTask?.cancel()
        pendingTask = nil

        let immediate = isVisible || Date().timeIntervalSince(lastHideTime) < 0.35
        if immediate {
            show(owner: owner, title: title, shortcut: shortcut)
        } else {
            pendingTask = Task { @MainActor [weak self, weak owner] in
                try? await Task.sleep(nanoseconds: delayNanoseconds)
                guard !Task.isCancelled, let self, let owner else { return }
                let stillOwner = ObjectIdentifier(owner)
                guard self.currentHoverOwner == stillOwner,
                      self.suppressedOwner != stillOwner else { return }
                self.show(owner: owner, title: title, shortcut: shortcut)
            }
        }
    }

    public func hoverEnded(owner: NSView) {
        let id = ObjectIdentifier(owner)
        if currentHoverOwner == id {
            currentHoverOwner = nil
        }
        if suppressedOwner == id {
            suppressedOwner = nil
        }
        pendingTask?.cancel()
        pendingTask = nil
        if ownerID == id {
            hide()
        }
    }

    public func dismissForInteraction() {
        pendingTask?.cancel()
        pendingTask = nil
        suppressedOwner = ownerID ?? currentHoverOwner
        if isVisible {
            panel?.orderOut(nil)
        }
        isVisible = false
        ownerID = nil
        lastHideTime = .distantPast
    }

    public func hideAll() {
        pendingTask?.cancel()
        pendingTask = nil
        currentHoverOwner = nil
        suppressedOwner = nil
        hide()
    }

    private func hide() {
        if isVisible {
            panel?.orderOut(nil)
            lastHideTime = Date()
        }
        isVisible = false
        ownerID = nil
    }

    private func show(owner: NSView, title: String, shortcut: String?) {
        guard let win = owner.window else { return }
        let (p, hosting) = ensurePanel()
        hosting.rootView = TooltipBubbleView(title: title, shortcut: shortcut)
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        guard size.width > 1, size.height > 1 else { return }

        let minLevel = NSWindow.Level.popUpMenu.rawValue
        let targetLevel = max(minLevel, win.level.rawValue + 2)
        p.level = NSWindow.Level(rawValue: targetLevel)

        let rectInWin = owner.convert(owner.bounds, to: nil)
        let anchor = win.convertToScreen(rectInWin)
        let screenFrame = (win.screen ?? NSScreen.main)?.frame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        let rawX = anchor.midX - size.width * 0.5
        let maxX = max(screenFrame.minX + 6, screenFrame.maxX - size.width - 6)
        let clampedX = min(max(rawX, screenFrame.minX + 6), maxX)

        var y = anchor.minY - 6 - size.height
        if y < screenFrame.minY + 8 {
            y = anchor.maxY + 6
        }

        p.setFrame(CGRect(x: clampedX, y: y, width: size.width, height: size.height), display: true)
        p.orderFrontRegardless()
        isVisible = true
        ownerID = ObjectIdentifier(owner)
    }

    private func ensurePanel() -> (NSPanel, NSHostingView<TooltipBubbleView>) {
        if let panel, let hostingView {
            return (panel, hostingView)
        }
        let hosting = NSHostingView(rootView: TooltipBubbleView(title: "", shortcut: nil))
        let p = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.contentView = hosting
        self.panel = p
        self.hostingView = hosting
        return (p, hosting)
    }

    private func installMonitorIfNeeded() {
        guard localMonitor == nil else { return }
        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
        ) { event in
            Task { @MainActor in
                TooltipCenter.shared.dismissForInteraction()
            }
            return event
        }
    }
}

private final class TooltipAnchorNSView: NSView {
    var title: String = ""
    var shortcut: String?
    private var trackingArea: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        TooltipCenter.shared.hoverBegan(owner: self, title: title, shortcut: shortcut)
    }

    override func mouseExited(with event: NSEvent) {
        TooltipCenter.shared.hoverEnded(owner: self)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            TooltipCenter.shared.hoverEnded(owner: self)
        }
        super.viewWillMove(toWindow: newWindow)
    }
}

private struct TooltipAnchor: NSViewRepresentable {
    let title: String
    let shortcut: String?

    func makeNSView(context: Context) -> TooltipAnchorNSView {
        let view = TooltipAnchorNSView()
        view.title = title
        view.shortcut = shortcut
        return view
    }

    func updateNSView(_ nsView: TooltipAnchorNSView, context: Context) {
        nsView.title = title
        nsView.shortcut = shortcut
    }
}

public extension View {
    func lshotTooltip(_ title: String, shortcut: String? = nil) -> some View {
        self.background(TooltipAnchor(title: title, shortcut: shortcut))
            .accessibilityHint(Text(shortcut.map { "\(title) \($0)" } ?? title))
    }
}
