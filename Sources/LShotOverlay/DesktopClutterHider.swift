import Foundation
import Combine
import AppKit
import LShotCore

/// Zero-invasive multi-display desktop icon & macOS 15 widget mask (ADR-10).
/// Mounts borderless backdrop windows at `kCGDesktopIconWindowLevel + 1` (above desktop icons & widgets,
/// strictly below normal application windows) with zero Finder restart and zero flicker.
@MainActor
public final class DesktopClutterHider: ObservableObject {
    public static let shared = DesktopClutterHider()

    @Published public private(set) var isCurrentlyHidden: Bool = false

    private var maskWindows: [NSWindow] = []
    private var temporaryCaptureScopeDepth: Int = 0
    private var screenObserver: Any?
    private var spaceObserver: Any?

    public init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                if self?.isCurrentlyHidden == true {
                    self?.rebuildMaskWindows()
                }
            }
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                if self?.isCurrentlyHidden == true {
                    self?.rebuildMaskWindows()
                }
            }
        }

        if AppSettings.shared.desktopHideMode == .persistent {
            setHidden(true)
        }
    }

    public func togglePersistentHide() {
        if isCurrentlyHidden {
            AppSettings.shared.desktopHideMode = .off
            setHidden(false)
        } else {
            AppSettings.shared.desktopHideMode = .persistent
            setHidden(true)
        }
    }

    public func setHidden(_ hidden: Bool) {
        guard isCurrentlyHidden != hidden else {
            if hidden { rebuildMaskWindows() }
            return
        }
        isCurrentlyHidden = hidden
        if hidden {
            rebuildMaskWindows()
        } else {
            teardownMaskWindows()
        }
    }

    /// Automatically hides desktop clutter only for the duration of an active screenshot or recording when configured.
    public func beginCaptureSessionScope() {
        guard AppSettings.shared.desktopHideMode == .duringCaptureOnly else { return }
        temporaryCaptureScopeDepth += 1
        if !isCurrentlyHidden {
            setHidden(true)
        }
    }

    public func endCaptureSessionScope() {
        guard temporaryCaptureScopeDepth > 0 else { return }
        temporaryCaptureScopeDepth -= 1
        if temporaryCaptureScopeDepth == 0 && AppSettings.shared.desktopHideMode == .duringCaptureOnly {
            setHidden(false)
        }
    }

    public func refreshBackdropAppearance() {
        if isCurrentlyHidden {
            rebuildMaskWindows()
        }
    }

    private func rebuildMaskWindows() {
        teardownMaskWindows()
        // Level above desktop icons & Sequoia widgets, strictly below normal app windows
        let iconLevel = Int(CGWindowLevelForKey(.desktopIconWindow))
        let normalLevel = Int(CGWindowLevelForKey(.normalWindow))
        let targetLevel = min(iconLevel + 20, normalLevel - 1)

        for screen in NSScreen.screens {
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.level = NSWindow.Level(rawValue: targetLevel)
            win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
            win.ignoresMouseEvents = true
            win.hasShadow = false
            win.isReleasedWhenClosed = false
            win.contentView = DesktopBackdropView(frame: CGRect(origin: .zero, size: screen.frame.size), screen: screen)
            win.orderFrontRegardless()
            maskWindows.append(win)
        }
    }

    private func teardownMaskWindows() {
        for w in maskWindows {
            w.orderOut(nil)
        }
        maskWindows.removeAll()
    }
}

private final class DesktopBackdropView: NSView {
    private let resolvedImage: NSImage?
    private let fallbackColor: NSColor

    init(frame: CGRect, screen: NSScreen) {
        let settings = AppSettings.shared
        self.fallbackColor = settings.desktopMaskSolidColor.nsColor

        switch settings.desktopMaskFillSource {
        case .solidColor:
            self.resolvedImage = nil
        case .customWallpaper:
            if let path = settings.desktopMaskCustomImagePath, let img = NSImage(contentsOfFile: path) {
                self.resolvedImage = img
            } else {
                self.resolvedImage = Self.loadSystemWallpaper(for: screen)
            }
        case .systemWallpaper:
            self.resolvedImage = Self.loadSystemWallpaper(for: screen)
        }
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func loadSystemWallpaper(for screen: NSScreen) -> NSImage? {
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
            return NSImage(contentsOf: url)
        }
        return nil
    }

    override func draw(_ dirtyRect: NSRect) {
        fallbackColor.setFill()
        bounds.fill()
        guard let img = resolvedImage else { return }

        // Aspect-fill draw matching macOS wallpaper fill behavior
        let imgAspect = img.size.width / max(img.size.height, 1)
        let viewAspect = bounds.width / max(bounds.height, 1)
        var drawRect = bounds
        if imgAspect > viewAspect {
            let w = bounds.height * imgAspect
            drawRect = CGRect(x: (bounds.width - w) * 0.5, y: 0, width: w, height: bounds.height)
        } else {
            let h = bounds.width / imgAspect
            drawRect = CGRect(x: 0, y: (bounds.height - h) * 0.5, width: bounds.width, height: h)
        }
        img.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }
}
