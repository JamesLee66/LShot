import Foundation
import Combine
import AppKit
import SwiftUI
import Carbon
import LShotCore
import LShotGraphics

/// Manages LShot's Quick Access Overlay floating full-bleed thumbnail stack (ADR-19):
/// non-activating `NSPanel`, 4-corner docking, live thumbnail sizing (`180...360pt`), hover-only frosted controls,
/// direct file drag-out with "Close after dragging", outward swipe-to-dismiss, double-click to Annotate/Studio,
/// and in-place keyboard shortcuts (`⌘C`, `⌘S`, `⌘E`, `⌘P`, `Return`, `Esc`, `⌘W`).
@MainActor
public final class QuickAccessOverlayController: ObservableObject {
    public static let shared = QuickAccessOverlayController()

    @Published public private(set) var activeRecords: [HistoryRecord] = []
    @Published public private(set) var renderRevision: Int = 0
    @Published public var hoveredRecordID: UUID?

    public var onOpenAnnotate: ((HistoryRecord) -> Void)?
    public var onOpenStudio: ((HistoryRecord) -> Void)?
    public var onPinRecord: ((HistoryRecord) -> Void)?
    public var onRunOCR: ((HistoryRecord) -> Void)?
    public var onTranslate: ((HistoryRecord) -> Void)?
    public var onSaveRecord: ((HistoryRecord) -> Void)?
    public var onRenderCompositeImage: ((HistoryRecord) -> CGImage?)?
    public var onQuickExportVideo: ((HistoryRecord, Bool) async -> URL?)?

    private var panel: QuickAccessFloatingPanel?
    private var autoDismissTimers: [UUID: Timer] = [:]
    private var cancellables = Set<AnyCancellable>()
    private var localKeyMonitor: Any?

    public init() {
        NotificationCenter.default.publisher(for: .lshotCaptureDidUpdate)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                let updatedID = note.userInfo?["id"] as? UUID
                self?.refreshDisplayedRecord(id: updatedID)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .lshotLanguageDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.renderRevision &+= 1
                self?.repositionPanel()
            }
            .store(in: &cancellables)

        AppSettings.shared.$quickAccessCorner
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.repositionPanel(animate: true) }
            .store(in: &cancellables)

        AppSettings.shared.$quickAccessCardWidth
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.renderRevision &+= 1
                self?.repositionPanel(animate: false)
            }
            .store(in: &cancellables)

        installOverlayKeyMonitor()
    }

    public func present(record: HistoryRecord) {
        activeRecords.removeAll { $0.id == record.id }
        activeRecords.insert(record, at: 0)
        if activeRecords.count > 6 {
            let dropped = activeRecords.removeLast()
            HistoryManager.shared.markRecentlyClosed(id: dropped.id)
        }
        hoveredRecordID = record.id
        renderRevision &+= 1
        ensurePanelVisible()
        scheduleAutoDismissIfNeeded(for: record.id)
    }

    public func dismiss(id: UUID, markRecentlyClosed: Bool = true) {
        autoDismissTimers[id]?.invalidate()
        autoDismissTimers.removeValue(forKey: id)
        if markRecentlyClosed {
            HistoryManager.shared.markRecentlyClosed(id: id)
        }
        activeRecords.removeAll { $0.id == id }
        if hoveredRecordID == id {
            hoveredRecordID = activeRecords.first?.id
        }
        if activeRecords.isEmpty {
            panel?.orderOut(nil)
        } else {
            repositionPanel(animate: true)
        }
    }

    public func dismissAll() {
        for rec in activeRecords {
            autoDismissTimers[rec.id]?.invalidate()
            HistoryManager.shared.markRecentlyClosed(id: rec.id)
        }
        autoDismissTimers.removeAll()
        activeRecords.removeAll()
        hoveredRecordID = nil
        panel?.orderOut(nil)
    }

    public func saveAll() {
        for rec in activeRecords {
            onSaveRecord?(rec)
        }
    }

    public func openPrimaryEditor(for record: HistoryRecord) {
        if record.manifest.kind.isVideoOrGIF {
            onOpenStudio?(record)
        } else {
            onOpenAnnotate?(record)
        }
    }

    public func copyRecordToClipboard(_ rec: HistoryRecord) {
        if rec.manifest.kind.isVideoOrGIF {
            if let url = prepareDragExportURL(for: rec) {
                ClipboardSyncBus.shared.copyFileURLToClipboard(url, captureID: rec.id)
            }
        } else if let cg = resolvedCGImage(for: rec) {
            ClipboardSyncBus.shared.copyImageToClipboard(cg, backingScale: rec.manifest.backingScaleFactor, captureID: rec.id)
        }
    }

    public func cardSize(for record: HistoryRecord) -> CGSize {
        let w = CGFloat(min(max(AppSettings.shared.quickAccessCardWidth, 180.0), 360.0))
        let pw = CGFloat(max(record.manifest.pixelWidth, 1))
        let ph = CGFloat(max(record.manifest.pixelHeight, 1))
        let rawAspect = ph / pw
        let clampedAspect = min(max(rawAspect, 0.52), 0.82)
        return CGSize(width: w, height: round(w * clampedAspect))
    }

    /// Prepares a concrete temporary file URL with formatted name (`LShot YYYY-MM-DD...@2x.png` / `.mp4` / `.gif`)
    /// for instant drag-and-drop into messaging apps, collaboration tools, Finder, or web browsers.
    public func prepareDragExportURL(for record: HistoryRecord) -> URL? {
        let settings = AppSettings.shared
        let dir = BundleStore.shared.tempDragDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        if record.manifest.kind.isVideoOrGIF {
            if record.manifest.kind == .gif, FileManager.default.fileExists(atPath: record.quickExportGIFURL.path) {
                let fname = FilenameTemplateEngine.formatFilename(
                    template: settings.filenameTemplate,
                    date: record.manifest.createdAt,
                    appName: record.manifest.sourceAppName,
                    kind: .gif,
                    fileExtension: "gif"
                )
                let dst = dir.appendingPathComponent(fname)
                try? FileManager.default.removeItem(at: dst)
                try? FileManager.default.copyItem(at: record.quickExportGIFURL, to: dst)
                return dst
            }
            if FileManager.default.fileExists(atPath: record.quickExportVideoURL.path) {
                let fname = FilenameTemplateEngine.formatFilename(
                    template: settings.filenameTemplate,
                    date: record.manifest.createdAt,
                    appName: record.manifest.sourceAppName,
                    kind: .recording,
                    fileExtension: "mp4"
                )
                let dst = dir.appendingPathComponent(fname)
                try? FileManager.default.removeItem(at: dst)
                try? FileManager.default.copyItem(at: record.quickExportVideoURL, to: dst)
                return dst
            }
            if FileManager.default.fileExists(atPath: record.cleanScreenVideoURL.path) {
                return record.cleanScreenVideoURL
            }
            return nil
        }

        guard let cg = resolvedCGImage(for: record) else { return nil }
        let fmt = settings.defaultImageFormat
        let fname = FilenameTemplateEngine.formatFilename(
            template: settings.filenameTemplate,
            date: record.manifest.createdAt,
            appName: record.manifest.sourceAppName,
            kind: record.manifest.kind,
            backingScale: record.manifest.backingScaleFactor,
            keepRetina2xTag: settings.keepRetina2x,
            fileExtension: fmt.fileExtension
        )
        let dst = dir.appendingPathComponent(fname)
        if let encoded = try? ImageExporter.encode(
            image: cg,
            format: fmt,
            jpegQuality: settings.jpegQuality,
            backingScale: record.manifest.backingScaleFactor,
            keepRetina2x: settings.keepRetina2x
        ) {
            try? encoded.write(to: dst, options: .atomic)
            return dst
        }
        return record.compositeImageURL
    }

    public func focusPanelWithoutActivatingApp() {
        panel?.makeKey()
    }

    // MARK: - Private Helpers & Keyboard Shortcut Monitor

    private func resolvedCGImage(for record: HistoryRecord) -> CGImage? {
        if let rendered = onRenderCompositeImage?(record) {
            return rendered
        }
        let sourceURL = FileManager.default.fileExists(atPath: record.isolatedWindowImageURL.path) && record.manifest.kind == .window
            ? record.isolatedWindowImageURL
            : record.compositeImageURL
        return BundleStore.shared.loadCGImage(at: sourceURL)
    }

    private func installOverlayKeyMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible, !self.activeRecords.isEmpty else {
                return event
            }
            let mouseInPanel = panel.frame.insetBy(dx: -8, dy: -8).contains(NSEvent.mouseLocation)
            guard panel.isKeyWindow || mouseInPanel else {
                return event
            }
            if self.handleOverlayKeyDown(event) {
                return nil
            }
            return event
        }
    }

    @discardableResult
    fileprivate func handleOverlayKeyDown(_ event: NSEvent) -> Bool {
        guard let target = activeRecords.first(where: { $0.id == hoveredRecordID }) ?? activeRecords.first else {
            return false
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if mods.contains(.command) {
            switch chars {
            case "c":
                copyRecordToClipboard(target)
                return true
            case "s":
                onSaveRecord?(target)
                return true
            case "e":
                openPrimaryEditor(for: target)
                return true
            case "p":
                if !target.manifest.kind.isVideoOrGIF {
                    onPinRecord?(target)
                    return true
                }
            case "w":
                dismiss(id: target.id)
                return true
            default:
                break
            }
        }

        switch Int(event.keyCode) {
        case kVK_Escape:
            dismiss(id: target.id)
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            onSaveRecord?(target)
            dismiss(id: target.id)
            return true
        default:
            return false
        }
    }

    private func refreshDisplayedRecord(id: UUID?) {
        var changed = false
        for i in activeRecords.indices {
            if id == nil || activeRecords[i].id == id {
                if let reloaded = try? BundleStore.shared.loadRecord(at: activeRecords[i].bundleURL) {
                    activeRecords[i] = reloaded
                    changed = true
                }
            }
        }
        if changed {
            renderRevision &+= 1
            repositionPanel(animate: false)
        }
    }

    private func scheduleAutoDismissIfNeeded(for id: UUID) {
        autoDismissTimers[id]?.invalidate()
        let delay = AppSettings.shared.quickAccessAutoDismissSeconds
        guard delay >= 1.0 else { return }
        autoDismissTimers[id] = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.dismiss(id: id)
            }
        }
    }

    private func ensurePanelVisible() {
        if panel == nil {
            let p = QuickAccessFloatingPanel(
                contentRect: CGRect(x: 20, y: 20, width: 268, height: 190),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .floating
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.becomesKeyOnlyIfNeeded = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.contentView = NSHostingView(rootView: QuickAccessStackView(controller: self))
            self.panel = p
        }
        repositionPanel(animate: false)
        panel?.orderFrontRegardless()
    }

    public func repositionPanel(animate: Bool = false) {
        guard let panel, !activeRecords.isEmpty,
              let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visibleRecords = Array(activeRecords.prefix(3))
        let cardW = CGFloat(min(max(AppSettings.shared.quickAccessCardWidth, 180.0), 360.0))
        let panelW = cardW + 24
        let headerExtra: CGFloat = activeRecords.count > 1 ? 38 : 0
        let cardsHeight = visibleRecords.reduce(CGFloat(0)) { $0 + cardSize(for: $1).height }
        let spacingTotal = CGFloat(max(0, visibleRecords.count - 1)) * 12
        let totalH = headerExtra + cardsHeight + spacingTotal + 24

        let vf = screen.visibleFrame
        let margin: CGFloat = 18
        let corner = AppSettings.shared.quickAccessCorner

        let originX: CGFloat
        let originY: CGFloat
        switch corner {
        case .bottomLeft:
            originX = vf.minX + margin
            originY = vf.minY + margin
        case .bottomRight:
            originX = vf.maxX - panelW - margin
            originY = vf.minY + margin
        case .topLeft:
            originX = vf.minX + margin
            originY = vf.maxY - totalH - margin
        case .topRight:
            originX = vf.maxX - panelW - margin
            originY = vf.maxY - totalH - margin
        }

        let targetFrame = CGRect(x: originX, y: originY, width: panelW, height: totalH)
        panel.setFrame(targetFrame, display: true, animate: animate)
    }
}

private final class QuickAccessFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Full-Bleed Quick Access Cards Stack

private struct QuickAccessStackView: View {
    @ObservedObject var controller: QuickAccessOverlayController
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        let _ = l10n.revision
        let _ = controller.renderRevision
        let isRightSide = (settings.quickAccessCorner == .bottomRight || settings.quickAccessCorner == .topRight)

        VStack(alignment: isRightSide ? .trailing : .leading, spacing: 12) {
            if controller.activeRecords.count > 1 {
                HStack(spacing: 10) {
                    Text(l10n.tr(.quickAccessStackCountFormat, controller.activeRecords.count))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button(l10n.tr(.actionSaveAll)) { controller.saveAll() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11, weight: .semibold))
                    Button(l10n.tr(.actionCloseAll)) { controller.dismissAll() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11, weight: .semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
            }

            ForEach(Array(controller.activeRecords.prefix(3))) { record in
                QuickAccessCardView(record: record, controller: controller, revision: controller.renderRevision)
            }
        }
        .padding(12)
    }
}

private struct QuickAccessCardView: View {
    let record: HistoryRecord
    @ObservedObject var controller: QuickAccessOverlayController
    let revision: Int
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var settings = AppSettings.shared

    @State private var isHovered = false
    @State private var swipeOffset: CGFloat = 0

    private var outwardDirection: CGFloat {
        (settings.quickAccessCorner == .bottomRight || settings.quickAccessCorner == .topRight) ? 1.0 : -1.0
    }

    var body: some View {
        let _ = l10n.revision
        let size = controller.cardSize(for: record)

        ZStack {
            // 1. Full-bleed edge-to-edge draggable & double-clickable thumbnail surface
            DraggableThumbnailNSViewRepresentable(
                record: record,
                revision: revision,
                controller: controller,
                onSwipeDelta: { dx in
                    handleTrackpadOutwardSwipe(deltaX: dx, cardWidth: size.width)
                }
            )
            .frame(width: size.width, height: size.height)
            .help(l10n.tr(.quickAccessDragHint))

            // 2. Silent-mode minimal video/GIF duration pill (bottom-right, hides when hover controls appear)
            if record.manifest.kind.isVideoOrGIF && !isHovered {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(videoDurationBadgeText)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.68), in: Capsule())
                            .padding(8)
                    }
                }
                .allowsHitTesting(false)
            }

            // 3. Hover-Only Floating Controls Scrim
            if isHovered {
                ZStack {
                    // Bottom subtle dark gradient legibility veil
                    VStack {
                        Spacer()
                        LinearGradient(
                            colors: [.clear, .black.opacity(0.74)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: min(64, size.height * 0.48))
                    }
                    .allowsHitTesting(false)

                    // Top-left circular `✕` close & top-right `⋯` More menu
                    VStack {
                        HStack {
                            Button {
                                triggerSlideOutDismiss()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 22, height: 22)
                                    .background(Color.black.opacity(0.64), in: Circle())
                                    .overlay(Circle().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                            .help("\(l10n.tr(.actionClose)) (Esc)")

                            Spacer()

                            MoreActionsMenuButtonRepresentable(
                                record: record,
                                controller: controller,
                                tooltip: l10n.tr(.quickAccessMoreActions)
                            )
                            .frame(width: 24, height: 22)
                        }
                        .padding(8)

                        Spacer()

                        // Bottom floating frosted action pills
                        HStack(spacing: 5) {
                            if record.manifest.kind.isVideoOrGIF {
                                floatingPill(icon: "slider.horizontal.below.rectangle", label: l10n.tr(.actionOpenStudio), prominent: true) {
                                    controller.onOpenStudio?(record)
                                }
                            } else {
                                floatingPill(icon: "pencil.tip.crop.circle", label: l10n.tr(.actionAnnotate), prominent: true) {
                                    controller.onOpenAnnotate?(record)
                                }
                                floatingIconButton(icon: "pin.fill", tip: "\(l10n.tr(.actionPin)) (⌘P)") {
                                    controller.onPinRecord?(record)
                                }
                            }

                            Spacer(minLength: 2)

                            floatingIconButton(icon: "doc.on.doc.fill", tip: "\(l10n.tr(.actionCopy)) (⌘C)") {
                                controller.copyRecordToClipboard(record)
                            }
                            floatingIconButton(icon: "square.and.arrow.down.fill", tip: "\(l10n.tr(.actionSave)) (⌘S)") {
                                controller.onSaveRecord?(record)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                    }
                }
                .transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(isHovered ? 0.36 : 0.22), lineWidth: 1)
        )
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.25))
                .shadow(color: .black.opacity(0.38), radius: 14, y: 6)
        )
        .offset(x: swipeOffset)
        .opacity(max(0.15, 1.0 - Double(abs(swipeOffset)) / Double(max(size.width, 1))))
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovered = hovering
            }
            if hovering {
                controller.hoveredRecordID = record.id
            }
        }
    }

    private var videoDurationBadgeText: String {
        if record.manifest.kind == .gif {
            return "GIF"
        }
        let secs = Int(round(record.manifest.durationSeconds ?? 0))
        return String(format: "%02d:%02d", secs / 60, secs % 60)
    }

    private func floatingPill(icon: String, label: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                Text(label).font(.system(size: 11, weight: .semibold)).lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                prominent ? Color.accentColor.opacity(0.92) : Color.black.opacity(0.58),
                in: Capsule()
            )
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.8))
        }
        .buttonStyle(.plain)
        .help("\(label) (⌘E)")
    }

    private func floatingIconButton(icon: String, tip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 25)
                .background(Color.black.opacity(0.58), in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8))
        }
        .buttonStyle(.plain)
        .help(tip)
    }

    private func handleTrackpadOutwardSwipe(deltaX: CGFloat, cardWidth: CGFloat) {
        let aligned = deltaX * outwardDirection
        if aligned > 0 {
            swipeOffset += deltaX
            if abs(swipeOffset) > cardWidth * 0.42 {
                triggerSlideOutDismiss()
            }
        } else if swipeOffset != 0 {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                swipeOffset = 0
            }
        }
    }

    private func triggerSlideOutDismiss() {
        let width = controller.cardSize(for: record).width
        withAnimation(.easeIn(duration: 0.16)) {
            swipeOffset = outwardDirection * (width + 36)
        }
        let id = record.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            controller.dismiss(id: id)
        }
    }
}

// MARK: - Full-Bleed AppKit NSDraggingSource + Double-Click + Outward Swipe Surface

private struct DraggableThumbnailNSViewRepresentable: NSViewRepresentable {
    let record: HistoryRecord
    let revision: Int
    let controller: QuickAccessOverlayController
    let onSwipeDelta: (CGFloat) -> Void

    func makeNSView(context: Context) -> DraggableThumbnailView {
        let v = DraggableThumbnailView(record: record, controller: controller)
        v.onSwipeDelta = onSwipeDelta
        return v
    }

    func updateNSView(_ nsView: DraggableThumbnailView, context: Context) {
        nsView.record = record
        nsView.onSwipeDelta = onSwipeDelta
        nsView.reloadImage()
    }
}

private final class DraggableThumbnailView: NSView, NSDraggingSource {
    var record: HistoryRecord
    weak var controller: QuickAccessOverlayController?
    var onSwipeDelta: ((CGFloat) -> Void)?

    private var previewImage: NSImage?
    private var mouseDownPoint: CGPoint?
    private var didStartDragSession = false

    init(record: HistoryRecord, controller: QuickAccessOverlayController) {
        self.record = record
        self.controller = controller
        super.init(frame: .zero)
        reloadImage()
    }

    required init?(coder: NSCoder) { fatalError() }

    func reloadImage() {
        if let img = NSImage(contentsOf: record.previewThumbURL) {
            previewImage = img
        } else if let img = NSImage(contentsOf: record.compositeImageURL) {
            previewImage = img
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.11, green: 0.12, blue: 0.15, alpha: 1.0).setFill()
        dirtyRect.fill()
        guard let img = previewImage, img.size.width > 0, img.size.height > 0 else { return }

        // Edge-to-edge aspect-fill crop so card has zero ugly letterbox bars
        let imgAspect = img.size.width / img.size.height
        let viewAspect = bounds.width / max(bounds.height, 1)
        var drawRect = bounds
        if imgAspect > viewAspect {
            let scaledW = bounds.height * imgAspect
            drawRect = CGRect(x: (bounds.width - scaledW) * 0.5, y: 0, width: scaledW, height: bounds.height)
        } else {
            let scaledH = bounds.width / imgAspect
            drawRect = CGRect(x: 0, y: (bounds.height - scaledH) * 0.5, width: bounds.width, height: scaledH)
        }
        NSGraphicsContext.current?.imageInterpolation = .high
        img.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) && abs(event.scrollingDeltaX) > 1.5 {
            onSwipeDelta?(event.scrollingDeltaX)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didStartDragSession = false
        controller?.hoveredRecordID = record.id
        controller?.focusPanelWithoutActivatingApp()
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didStartDragSession else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if let start = mouseDownPoint, hypot(pt.x - start.x, pt.y - start.y) < 3.5 {
            return
        }

        // Option-drag toward screen edge performs swipe dismiss; normal drag initiates native file drag-out
        if event.modifierFlags.contains(.option), let start = mouseDownPoint {
            onSwipeDelta?(pt.x - start.x)
            mouseDownPoint = pt
            return
        }

        guard let controller, let fileURL = controller.prepareDragExportURL(for: record) else { return }
        didStartDragSession = true
        let item = NSDraggingItem(pasteboardWriter: fileURL as NSURL)
        let thumb = previewImage ?? NSImage(size: NSSize(width: 140, height: 92))
        item.setDraggingFrame(bounds, contents: thumb)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownPoint = nil }
        guard !didStartDragSession else { return }
        if event.clickCount == 2 {
            controller?.openPrimaryEditor(for: record)
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        didStartDragSession = false
        guard operation != [], AppSettings.shared.closeOverlayAfterDragging else { return }
        let id = record.id
        Task { @MainActor [weak controller] in
            controller?.dismiss(id: id)
        }
    }
}

// MARK: - Top-Right `⋯` More Actions PopUp Menu (OCR, Save As, System Share)

private struct MoreActionsMenuButtonRepresentable: NSViewRepresentable {
    let record: HistoryRecord
    let controller: QuickAccessOverlayController
    let tooltip: String

    func makeNSView(context: Context) -> NSButton {
        let btn = NSButton(frame: CGRect(x: 0, y: 0, width: 24, height: 22))
        btn.bezelStyle = .texturedRounded
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.backgroundColor = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.62)
        btn.layer?.cornerRadius = 11
        btn.layer?.borderWidth = 0.8
        btn.layer?.borderColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.24)
        let symCfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        btn.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: tooltip)?.withSymbolConfiguration(symCfg)
        btn.contentTintColor = .white
        btn.target = context.coordinator
        btn.action = #selector(Coordinator.showMoreMenu(_:))
        btn.toolTip = tooltip
        return btn
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        nsView.toolTip = tooltip
        context.coordinator.record = record
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(record: record, controller: controller)
    }

    final class Coordinator: NSObject {
        var record: HistoryRecord
        weak var controller: QuickAccessOverlayController?

        init(record: HistoryRecord, controller: QuickAccessOverlayController) {
            self.record = record
            self.controller = controller
        }

        @MainActor
        @objc func showMoreMenu(_ sender: NSButton) {
            let l10n = LocalizationManager.shared
            let menu = NSMenu()

            if !record.manifest.kind.isVideoOrGIF {
                let ocrItem = NSMenuItem(title: l10n.tr(.actionOCR), action: #selector(triggerOCR), keyEquivalent: "")
                ocrItem.target = self
                ocrItem.image = NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: nil)
                menu.addItem(ocrItem)

                let translateItem = NSMenuItem(title: l10n.tr(.actionTranslate), action: #selector(triggerTranslate), keyEquivalent: "")
                translateItem.target = self
                translateItem.image = NSImage(systemSymbolName: "character.bubble", accessibilityDescription: nil)
                menu.addItem(translateItem)
            }

            let saveItem = NSMenuItem(title: l10n.tr(.actionSaveAs), action: #selector(triggerSave), keyEquivalent: "")
            saveItem.target = self
            saveItem.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: nil)
            menu.addItem(saveItem)

            let shareItem = NSMenuItem(title: l10n.tr(.actionShare), action: #selector(triggerShare(_:)), keyEquivalent: "")
            shareItem.target = self
            shareItem.representedObject = sender
            shareItem.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
            menu.addItem(shareItem)

            menu.popUp(positioning: nil, at: CGPoint(x: 0, y: sender.bounds.height + 4), in: sender)
        }

        @MainActor
        @objc private func triggerOCR() {
            controller?.onRunOCR?(record)
        }

        @MainActor
        @objc private func triggerTranslate() {
            controller?.onTranslate?(record)
        }

        @MainActor
        @objc private func triggerSave() {
            controller?.onSaveRecord?(record)
        }

        @MainActor
        @objc private func triggerShare(_ item: NSMenuItem) {
            guard let sender = item.representedObject as? NSButton,
                  let url = controller?.prepareDragExportURL(for: record) else { return }
            let picker = NSSharingServicePicker(items: [url])
            picker.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }
}
