import Foundation
import Combine
import AppKit
import SwiftUI
import Carbon
import UniformTypeIdentifiers
import LShotCore
import LShotGraphics

/// Manages open non-destructive Annotate & Background editor windows with instant 12-language title hot-reload.
@MainActor
public final class AnnotateWindowManager {
    public static let shared = AnnotateWindowManager()

    public var onPinRecord: ((HistoryRecord) -> Void)?

    private var openWindows: [UUID: NSWindow] = [:]
    private var closeHooks: [UUID: WindowCloseHook] = [:]
    private var langObserver: Any?

    public init() {
        langObserver = NotificationCenter.default.addObserver(
            forName: .lshotLanguageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                let newTitle = LocalizationManager.shared.tr(.windowTitleAnnotate)
                for win in self?.openWindows.values ?? [:].values {
                    win.title = newTitle
                }
            }
        }
    }

    public func openEditor(for record: HistoryRecord) {
        if let existing = openWindows[record.id] {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let vm = AnnotateEditorViewModel(record: record)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1160, height: 780),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = LocalizationManager.shared.tr(.windowTitleAnnotate)
        window.minSize = NSSize(width: 860, height: 580)
        window.center()
        window.isReleasedWhenClosed = false

        let delegate = WindowCloseHook { [weak self] in
            if !vm.consumeSkipCloseAutoCommit() {
                vm.commitToBundleAndSyncClipboard()
            }
            self?.openWindows.removeValue(forKey: record.id)
            self?.closeHooks.removeValue(forKey: record.id)
        }
        closeHooks[record.id] = delegate
        window.delegate = delegate

        vm.onRequestClose = { [weak window] in
            window?.close()
        }

        window.contentView = NSHostingView(rootView: AnnotateWorkbenchView(
            vm: vm,
            onPin: { [weak self] in
                vm.commitToBundleAndSyncClipboard()
                self?.onPinRecord?(record)
            },
            onDone: { [weak window] in
                vm.commitToBundleAndSyncClipboard()
                vm.markCloseAlreadyCommitted()
                window?.close()
            }
        ))

        openWindows[record.id] = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

private final class WindowCloseHook: NSObject, NSWindowDelegate {
    let onClose: () -> Void
    init(onClose: @escaping () -> Void) { self.onClose = onClose }
    func windowWillClose(_ notification: Notification) { onClose() }
}

// MARK: - Contextual Sub-Toolbar Category

public enum AnnotateContextCategory: Equatable {
    case none
    case arrow
    case shape(isEllipse: Bool)
    case lineOrPen(supportsDash: Bool)
    case redact
    case text
    case stepCounter
    case spotlight
    case loupe
}

// MARK: - Annotate ViewModel (V2 Fine Parameters, Handle Deformation & Live Sync)

@MainActor
public final class AnnotateEditorViewModel: ObservableObject {
    public let record: HistoryRecord
    public var onRequestClose: (() -> Void)?
    public var clipboardImageWriter: ((CGImage, Double, UUID?) -> Void)?
    private var skipNextCloseAutoCommit: Bool = false

    @Published public var document: AnnotationDocument {
        didSet { schedulePreviewRefresh() }
    }
    @Published public var activeTool: AnnotationToolKind = .select {
        didSet {
            let reset = AnnotationStrokeDefaults.shouldResetWidth(
                from: oldValue,
                to: activeTool,
                hasSelection: selectedItemID != nil
            )
            if reset {
                strokeWidth = AnnotationStrokeDefaults.defaultWidth
            }
        }
    }
    @Published public var selectedItemID: UUID? {
        didSet { syncInspectorFromSelectedItem() }
    }
    @Published public var showBackgroundDrawer: Bool = false

    // Fine per-tool & per-selection parameters (ADR-17 & ADR-18)
    @Published public var strokeColor: RGBAColor = .red
    @Published public var strokeWidth: Double = AnnotationStrokeDefaults.defaultWidth
    @Published public var drawObjectShadow: Bool = AppSettings.shared.drawShadowOnAnnotations
    @Published public var arrowBodyStyle: ArrowBodyStyle = .tapered
    @Published public var arrowPresetCurved: Bool = false
    @Published public var arrowPresetDoubleHeaded: Bool = false
    @Published public var dashPattern: StrokeDashPattern = .solid
    @Published public var shapeFillMode: ShapeFillMode = .outline
    @Published public var shapeCornerRadius: Double = 10.0
    @Published public var redactStyle: RedactStyle = .securePixelate
    @Published public var redactIntensity: Double = 0.55
    @Published public var fontSize: Double = 22.0
    @Published public var textBoxStyle: TextBoxStyle = .pillSolid
    @Published public var useLetterSteps: Bool = false
    @Published public var stepCounterRadius: Double = 14.0
    @Published public var spotlightIsEllipse: Bool = false
    @Published public var spotlightDimOpacity: Double = 0.58
    @Published public var loupeMagnification: Double = 2.2

    @Published public var exportFormat: ExportImageFormat = AppSettings.shared.defaultImageFormat
    @Published public var jpegQuality: Double = AppSettings.shared.jpegQuality
    @Published public private(set) var renderedComposite: CGImage?
    @Published public private(set) var workingBaseImage: CGImage?
    @Published public var smartRedactStatus: String?
    @Published public var viewport = CanvasViewport()
    @Published public private(set) var canvasViewportSize: CGSize = .zero

    private var undoStack: [AnnotationDocument] = []
    private var redoStack: [AnnotationDocument] = []
    private var isSyncingSelection = false

    public init(record: HistoryRecord) {
        self.record = record
        let loaded = BundleStore.shared.loadAnnotations(in: record.bundleURL)
        self.document = loaded
        refreshRenderedImages()
    }

    public func nextAvailableStepNumber(useLetters: Bool) -> Int {
        StepCounterNumberPool.nextAvailable(in: document.items, useLetters: useLetters)
    }

    public var hasStepCounters: Bool {
        StepCounterNumberPool.containsCounters(document.items)
    }

    public func resetStepCounters() {
        guard hasStepCounters else { return }
        pushUndoSnapshot()
        document.items.removeAll { item in
            if case .stepCounter = item.payload { return true }
            return false
        }
        if let sel = selectedItemID, !document.items.contains(where: { $0.id == sel }) {
            selectedItemID = nil
        }
    }

    public var selectedItemIndex: Int? {
        guard let id = selectedItemID else { return nil }
        return document.items.firstIndex(where: { $0.id == id })
    }

    public var selectedItem: AnnotationItem? {
        guard let idx = selectedItemIndex else { return nil }
        return document.items[idx]
    }

    public var contextCategory: AnnotateContextCategory {
        if let item = selectedItem {
            switch item.payload {
            case .arrow:
                return .arrow
            case let .shape(kind, _, _, _, _, _):
                if kind == .line { return .lineOrPen(supportsDash: true) }
                return .shape(isEllipse: kind == .ellipse)
            case let .freehand(_, isHi, _, _):
                return .lineOrPen(supportsDash: !isHi)
            case .redact:
                return .redact
            case .text:
                return .text
            case .stepCounter:
                return .stepCounter
            case .spotlight:
                return .spotlight
            case .loupe:
                return .loupe
            case .stickerImage:
                return .none
            }
        }

        switch activeTool {
        case .arrow, .curvedArrow, .doubleArrow:
            return .arrow
        case .rectangle, .filledRectangle:
            return .shape(isEllipse: false)
        case .ellipse:
            return .shape(isEllipse: true)
        case .line, .pen:
            return .lineOrPen(supportsDash: true)
        case .highlighter:
            return .lineOrPen(supportsDash: false)
        case .redactPixelate, .redactBlur, .redactSolid:
            return .redact
        case .text:
            return .text
        case .stepCounter:
            return .stepCounter
        case .spotlight:
            return .spotlight
        case .loupe:
            return .loupe
        case .select, .cropExpand, .stickerImage, .background:
            return .none
        }
    }

    // MARK: - Bidirectional Live Selection Parameter Sync

    private func syncInspectorFromSelectedItem() {
        guard let item = selectedItem else { return }
        isSyncingSelection = true
        defer { isSyncingSelection = false }

        drawObjectShadow = item.hasShadow
        switch item.payload {
        case let .arrow(s, cp, e, dbl, col, lw):
            strokeColor = col
            strokeWidth = max(1.0, lw * 0.5)
            arrowBodyStyle = item.arrowBodyStyle
            dashPattern = item.dashPattern
            arrowPresetDoubleHeaded = dbl
            arrowPresetCurved = (cp != nil && hypot(e.x - s.x, e.y - s.y) > 1)
        case let .shape(kind, _, _, cr, col, lw):
            strokeColor = col
            strokeWidth = max(1.0, lw * 0.5)
            dashPattern = item.dashPattern
            if kind != .line {
                shapeFillMode = item.shapeFillMode
                shapeCornerRadius = cr
            }
        case let .freehand(_, _, col, lw):
            strokeColor = col
            strokeWidth = max(1.0, lw * 0.5)
            dashPattern = item.dashPattern
        case let .redact(_, st, inten, sc):
            redactStyle = st
            redactIntensity = inten
            if st == .solid { strokeColor = sc }
        case let .text(_, _, fs, tc, pf, _):
            textBoxStyle = item.textBoxStyle
            fontSize = max(12.0, fs * 0.5)
            strokeColor = pf ?? tc
        case let .stepCounter(_, _, _, letters, col, r):
            strokeColor = col
            useLetterSteps = letters
            stepCounterRadius = r
        case let .spotlight(_, ell, _):
            spotlightIsEllipse = ell
            spotlightDimOpacity = item.spotlightDimOpacity
        case let .loupe(_, _, mag, bc):
            strokeColor = bc
            loupeMagnification = mag
        case .stickerImage:
            break
        }
    }

    public func updateStrokeColor(_ color: RGBAColor, recordUndo: Bool = true) {
        strokeColor = color
        guard !isSyncingSelection, let idx = selectedItemIndex else { return }
        if recordUndo { pushUndoSnapshot() }
        document.items[idx].applyColor(color)
    }

    public func updateStrokeWidth(_ width: Double, recordUndo: Bool = false) {
        let clamped = min(max(width, 1.0), 24.0)
        strokeWidth = clamped
        guard !isSyncingSelection, let idx = selectedItemIndex else { return }
        if recordUndo { pushUndoSnapshot() }
        document.items[idx].applyStrokeWidth(clamped * 2.0)
    }

    public func updateObjectShadow(_ enabled: Bool) {
        drawObjectShadow = enabled
        guard !isSyncingSelection, let idx = selectedItemIndex else { return }
        pushUndoSnapshot()
        document.items[idx].hasShadow = enabled
    }

    public func selectArrowVariant(body: ArrowBodyStyle, curved: Bool, doubleHeaded: Bool) {
        arrowBodyStyle = body
        arrowPresetCurved = curved
        arrowPresetDoubleHeaded = doubleHeaded
        guard !isSyncingSelection, let idx = selectedItemIndex,
              case let .arrow(s, cp, e, _, col, lw) = document.items[idx].payload else { return }
        pushUndoSnapshot()
        document.items[idx].arrowBodyStyle = body
        let newCP: CGPoint?
        if curved {
            if let cp {
                newCP = cp
            } else {
                let mid = CGPoint(x: (s.x + e.x) * 0.5, y: (s.y + e.y) * 0.5)
                let dx = e.x - s.x
                let dy = e.y - s.y
                newCP = CGPoint(x: mid.x - dy * 0.24, y: mid.y + dx * 0.24)
            }
        } else {
            newCP = nil
        }
        document.items[idx].payload = .arrow(start: s, controlPoint: newCP, end: e, isDoubleHeaded: doubleHeaded, color: col, lineWidth: lw)
    }

    public func updateDashPattern(_ pattern: StrokeDashPattern) {
        dashPattern = pattern
        guard !isSyncingSelection, let idx = selectedItemIndex else { return }
        pushUndoSnapshot()
        document.items[idx].dashPattern = pattern
        if pattern != .solid && document.items[idx].arrowBodyStyle == .tapered {
            document.items[idx].arrowBodyStyle = .classic
        }
    }

    public func updateShapeFillMode(_ mode: ShapeFillMode) {
        shapeFillMode = mode
        guard !isSyncingSelection, let idx = selectedItemIndex else { return }
        pushUndoSnapshot()
        document.items[idx].shapeFillMode = mode
        if case let .shape(kind, s, e, cr, col, lw) = document.items[idx].payload, kind == .filledRectangle && mode != .solid {
            document.items[idx].payload = .shape(kind: .rectangle, start: s, end: e, cornerRadius: cr, color: col, lineWidth: lw)
        }
    }

    public func updateShapeCornerRadius(_ radius: Double) {
        let clamped = min(max(radius, 0), 36)
        shapeCornerRadius = clamped
        guard !isSyncingSelection, let idx = selectedItemIndex,
              case let .shape(kind, s, e, _, col, lw) = document.items[idx].payload, kind != .line else { return }
        document.items[idx].payload = .shape(kind: kind, start: s, end: e, cornerRadius: clamped, color: col, lineWidth: lw)
    }

    public func updateRedactStyle(_ style: RedactStyle) {
        redactStyle = style
        guard !isSyncingSelection, let idx = selectedItemIndex else { return }
        pushUndoSnapshot()
        document.items[idx].applyRedact(style: style)
    }

    public func updateRedactIntensity(_ intensity: Double) {
        let clamped = min(max(intensity, 0.10), 1.0)
        redactIntensity = clamped
        guard !isSyncingSelection, let idx = selectedItemIndex else { return }
        document.items[idx].applyRedact(intensity: clamped)
    }

    public func updateTextBoxStyle(_ style: TextBoxStyle) {
        textBoxStyle = style
        guard !isSyncingSelection, let idx = selectedItemIndex,
              case let .text(origin, txt, fs, _, _, _) = document.items[idx].payload else { return }
        pushUndoSnapshot()
        document.items[idx].textBoxStyle = style
        let pill: RGBAColor? = (style == .pillSolid || style == .pillTranslucent) ? strokeColor : nil
        let fg: RGBAColor = (style == .pillSolid || style == .pillTranslucent) ? .white : strokeColor
        document.items[idx].payload = .text(
            origin: origin,
            text: txt,
            fontSize: fs,
            textColor: fg,
            pillFill: pill,
            hasOutline: style == .outlined
        )
    }

    public func updateFontSize(_ size: Double) {
        let clamped = min(max(size, 12.0), 64.0)
        fontSize = clamped
        guard !isSyncingSelection, let idx = selectedItemIndex,
              case let .text(origin, txt, _, tc, pf, out) = document.items[idx].payload else { return }
        document.items[idx].payload = .text(origin: origin, text: txt, fontSize: clamped * 2.0, textColor: tc, pillFill: pf, hasOutline: out)
    }

    public func updateStepCounterStyle(useLetters: Bool? = nil, radius: Double? = nil) {
        if let useLetters { self.useLetterSteps = useLetters }
        if let radius { self.stepCounterRadius = min(max(radius, 14.0), 44.0) }
        guard !isSyncingSelection, let idx = selectedItemIndex,
              case let .stepCounter(c, tail, num, oldLetters, col, oldR) = document.items[idx].payload else { return }
        let targetLetters = useLetters ?? oldLetters
        let resolvedNum: Int
        if let useLetters, useLetters != oldLetters {
            resolvedNum = StepCounterNumberPool.nextAvailable(
                in: document.items,
                useLetters: useLetters,
                excluding: document.items[idx].id
            )
        } else {
            resolvedNum = num
        }
        document.items[idx].payload = .stepCounter(
            center: c,
            tailTarget: tail,
            number: resolvedNum,
            useLetters: targetLetters,
            color: col,
            radius: radius ?? oldR
        )
    }

    public func updateSpotlight(isEllipse: Bool? = nil, dimOpacity: Double? = nil) {
        if let isEllipse { self.spotlightIsEllipse = isEllipse }
        if let dimOpacity { self.spotlightDimOpacity = min(max(dimOpacity, 0.25), 0.85) }
        guard !isSyncingSelection, let idx = selectedItemIndex,
              case let .spotlight(rect, _, cr) = document.items[idx].payload else { return }
        if let isEllipse {
            document.items[idx].payload = .spotlight(rect: rect, isEllipse: isEllipse, cornerRadius: cr)
        }
        if dimOpacity != nil {
            for i in document.items.indices {
                if case .spotlight = document.items[i].payload {
                    document.items[i].spotlightDimOpacity = spotlightDimOpacity
                }
            }
        }
    }

    public func updateLoupeMagnification(_ mag: Double) {
        let clamped = min(max(mag, 1.5), 4.0)
        loupeMagnification = clamped
        guard !isSyncingSelection, let idx = selectedItemIndex,
              case let .loupe(c, r, _, bc) = document.items[idx].payload else { return }
        document.items[idx].payload = .loupe(center: c, radius: r, magnification: clamped, borderColor: bc)
    }

    /// `` ` `` / `+` (or `[` / `]`) quick size stepping.
    public func adjustActiveSize(delta: Double) {
        switch contextCategory {
        case .redact:
            pushUndoSnapshot()
            updateRedactIntensity(redactIntensity + delta * 0.08)
        case .text:
            pushUndoSnapshot()
            updateFontSize(fontSize + delta * 2.0)
        case .stepCounter:
            pushUndoSnapshot()
            updateStepCounterStyle(radius: stepCounterRadius + delta * 2.0)
        case .loupe:
            pushUndoSnapshot()
            updateLoupeMagnification(loupeMagnification + delta * 0.25)
        case .spotlight:
            pushUndoSnapshot()
            updateSpotlight(dimOpacity: spotlightDimOpacity + delta * 0.06)
        default:
            updateStrokeWidth(strokeWidth + delta * 1.5, recordUndo: true)
        }
    }

    // MARK: - Undo/Redo, Duplicate & Delete

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public func pushUndoSnapshot() {
        undoStack.append(document)
        if undoStack.count > 80 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    public func undo() {
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(document)
        document = prev
        if let sel = selectedItemID, !document.items.contains(where: { $0.id == sel }) {
            selectedItemID = nil
        }
    }

    public func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(document)
        document = next
    }

    public func duplicateSelectedItem() {
        guard let item = selectedItem else { return }
        pushUndoSnapshot()
        var copy = item
        copy.id = UUID()
        copy.translate(by: CGSize(width: 22, height: 22))
        if case let .stepCounter(c, tail, _, letters, col, r) = copy.payload {
            let num = nextAvailableStepNumber(useLetters: letters)
            copy.payload = .stepCounter(center: c, tailTarget: tail, number: num, useLetters: letters, color: col, radius: r)
        }
        document.items.append(copy)
        selectedItemID = copy.id
    }

    public func deleteSelectedItem() {
        guard let id = selectedItemID else { return }
        pushUndoSnapshot()
        document.items.removeAll { $0.id == id }
        selectedItemID = nil
    }

    // MARK: - Rotate / Flip / Resize / Expand Canvas

    public func rotateCounterClockwise() {
        pushUndoSnapshot()
        document.quarterTurnsClockwise = ((document.quarterTurnsClockwise + 3) % 4)
    }

    public func rotateClockwise() {
        pushUndoSnapshot()
        document.quarterTurnsClockwise = ((document.quarterTurnsClockwise + 1) % 4)
    }

    public func toggleFlipHorizontal() {
        pushUndoSnapshot()
        document.flipHorizontal.toggle()
    }

    public func toggleFlipVertical() {
        pushUndoSnapshot()
        document.flipVertical.toggle()
    }

    public func expandCanvasOutward(by pixels: Double = 64) {
        pushUndoSnapshot()
        document.canvasExpansion.top += pixels
        document.canvasExpansion.leading += pixels
        document.canvasExpansion.bottom += pixels
        document.canvasExpansion.trailing += pixels
    }

    public func resizeBaseImage(scaleFactor: Double) {
        guard let base = workingBaseImage else { return }
        pushUndoSnapshot()
        document.resizedPixelWidth = max(32, Int(round(Double(base.width) * scaleFactor)))
        document.resizedPixelHeight = max(32, Int(round(Double(base.height) * scaleFactor)))
    }

    // MARK: - Offline Apple Vision Smart Privacy Redaction

    public func runSmartAutoRedact() {
        guard let base = workingBaseImage else { return }
        let detected = SmartPrivacyRedactor.detectSensitiveRegions(in: base)
        let l10n = LocalizationManager.shared
        if detected.isEmpty {
            smartRedactStatus = l10n.tr(.smartRedactNoneFound)
        } else {
            pushUndoSnapshot()
            var redactions = SmartPrivacyRedactor.buildRedactionItems(from: detected, style: redactStyle)
            for i in redactions.indices {
                redactions[i].applyRedact(style: redactStyle, intensity: redactIntensity)
            }
            document.items.append(contentsOf: redactions)
            selectedItemID = redactions.last?.id
            smartRedactStatus = l10n.tr(.smartRedactFoundFormat, detected.count)
        }
    }

    public func importStickerOverlay() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic, .webP]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let img = BundleStore.shared.loadCGImage(at: url) else { return }

        let filename = "sticker_\(UUID().uuidString.prefix(8)).png"
        let dst = record.bundleURL.appendingPathComponent(filename)
        guard (try? BundleStore.writePNG(img, to: dst)) != nil else { return }

        let baseW = Double(workingBaseImage?.width ?? 600)
        let baseH = Double(workingBaseImage?.height ?? 400)
        let targetW = min(Double(img.width), baseW * 0.35)
        let targetH = targetW * Double(img.height) / Double(max(img.width, 1))
        let rect = CGRect(x: (baseW - targetW) * 0.5, y: (baseH - targetH) * 0.5, width: targetW, height: targetH)

        pushUndoSnapshot()
        let item = AnnotationItem(
            payload: .stickerImage(rect: rect, imageFilename: filename, opacity: 1.0),
            hasShadow: drawObjectShadow
        )
        document.items.append(item)
        selectedItemID = item.id
    }

    // MARK: - Persistence, Export & Live Clipboard/Overlay Sync (ADR-06)

    func markCloseAlreadyCommitted() {
        skipNextCloseAutoCommit = true
    }

    func consumeSkipCloseAutoCommit() -> Bool {
        let skipped = skipNextCloseAutoCommit
        skipNextCloseAutoCommit = false
        return skipped
    }

    @discardableResult
    public func commitToBundleAndSyncClipboard(forceCopyToClipboard: Bool = false) -> CGImage? {
        try? BundleStore.shared.saveAnnotations(document, in: record.bundleURL)
        guard let finalCG = AnnotationRenderer.render(
            record: record,
            document: document,
            addHairlineBorder: AppSettings.shared.add1pxScreenshotBorder
        ) else { return nil }
        self.renderedComposite = finalCG
        try? BundleStore.writeThumbnailJPEG(finalCG, maxDimension: 520, to: record.previewThumbURL)
        if forceCopyToClipboard || AppSettings.shared.autoCopyToClipboard {
            if let customWriter = clipboardImageWriter {
                customWriter(finalCG, record.manifest.backingScaleFactor, record.id)
            } else {
                ClipboardSyncBus.shared.copyImageToClipboard(
                    finalCG,
                    backingScale: record.manifest.backingScaleFactor,
                    captureID: record.id
                )
            }
        }
        HistoryManager.shared.refreshRecord(id: record.id)
        return finalCG
    }

    public func copyToClipboardNow() {
        if commitToBundleAndSyncClipboard(forceCopyToClipboard: true) != nil {
            SoundEffectsPlayer.play(.ocrCopied)
        }
    }

    public func copyToClipboardAndClose() {
        copyToClipboardNow()
        markCloseAlreadyCommitted()
        onRequestClose?()
    }

    public func exportToDisk() {
        commitToBundleAndSyncClipboard()
        guard let finalCG = renderedComposite else { return }
        let savePanel = NSSavePanel()
        let fname = FilenameTemplateEngine.formatFilename(
            template: AppSettings.shared.filenameTemplate,
            date: record.manifest.createdAt,
            appName: record.manifest.sourceAppName,
            kind: record.manifest.kind,
            backingScale: record.manifest.backingScaleFactor,
            keepRetina2xTag: AppSettings.shared.keepRetina2x,
            fileExtension: exportFormat.fileExtension
        )
        savePanel.nameFieldStringValue = fname
        guard savePanel.runModal() == .OK, let dst = savePanel.url else { return }
        if let data = try? ImageExporter.encode(
            image: finalCG,
            format: exportFormat,
            jpegQuality: jpegQuality,
            backingScale: record.manifest.backingScaleFactor,
            keepRetina2x: AppSettings.shared.keepRetina2x
        ) {
            try? data.write(to: dst, options: .atomic)
        }
    }

    public func exportProjectBundle() {
        commitToBundleAndSyncClipboard()
        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = "LShot Project.lshot"
        guard savePanel.runModal() == .OK, let dst = savePanel.url else { return }
        try? BundleStore.shared.exportProjectBundle(from: record, to: dst)
    }

    public var estimatedExportSizeText: String {
        guard let img = renderedComposite else { return "—" }
        return ImageExporter.estimateFormattedByteSize(image: img, format: exportFormat, jpegQuality: jpegQuality)
    }

    // MARK: - Canvas Viewport Zoom & Pan

    public var compositePixelSize: CGSize {
        guard let img = renderedComposite else { return .zero }
        return CGSize(width: CGFloat(img.width), height: CGFloat(img.height))
    }

    public var backingScale: Double {
        max(record.manifest.backingScaleFactor, 1.0)
    }

    public var zoomPercentLabel: String {
        let pct = viewport.zoomPercent(
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
        return "\(pct)%"
    }

    public func updateCanvasViewportSize(_ size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        if abs(canvasViewportSize.width - size.width) < 0.5 && abs(canvasViewportSize.height - size.height) < 0.5 {
            return
        }
        canvasViewportSize = size
        viewport.clampOffset(
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: size
        )
    }

    private var viewportCenterAnchor: CGPoint {
        CGPoint(x: canvasViewportSize.width * 0.5, y: canvasViewportSize.height * 0.5)
    }

    public func zoomIn() {
        let cur = viewport.effectiveZoom(
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
        let target = CanvasViewport.nextPreset(after: cur)
        viewport.setZoom(
            target,
            anchor: viewportCenterAnchor,
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
    }

    public func zoomOut() {
        let cur = viewport.effectiveZoom(
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
        let target = CanvasViewport.previousPreset(before: cur)
        viewport.setZoom(
            target,
            anchor: viewportCenterAnchor,
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
    }

    public func setZoomPreset(_ zoom: Double) {
        viewport.setZoom(
            zoom,
            anchor: viewportCenterAnchor,
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
    }

    public func zoomToFitWindow() {
        viewport.mode = .fitWindow
        viewport.contentOffset = .zero
        viewport.clampOffset(
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
    }

    public func zoomToFitWidth() {
        viewport.mode = .fitWidth
        viewport.contentOffset = .zero
        viewport.clampOffset(
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
    }

    public func zoomToActualSize() {
        setZoomPreset(1.0)
    }

    public func zoom(byFactor factor: Double, anchor: CGPoint) {
        let cur = viewport.effectiveZoom(
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
        viewport.setZoom(
            cur * factor,
            anchor: anchor,
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
    }

    public func pan(by delta: CGSize) {
        viewport.pan(
            by: delta,
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
    }

    public var displayedImageSize: CGSize {
        viewport.displayedSize(
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
    }

    public var isViewportScrollable: Bool {
        guard canvasViewportSize.width > 1, canvasViewportSize.height > 1 else { return false }
        let ds = displayedImageSize
        return ds.width > canvasViewportSize.width + 0.5 || ds.height > canvasViewportSize.height + 0.5
    }

    public func setScrollOffset(x: CGFloat? = nil, y: CGFloat? = nil) {
        var vp = viewport
        if let x { vp.contentOffset.x = x }
        if let y { vp.contentOffset.y = y }
        vp.clampOffset(
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
        viewport = vp
    }

    public func stepZoom(zoomIn: Bool, anchor: CGPoint) {
        let cur = viewport.effectiveZoom(
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
        let target = zoomIn
            ? CanvasViewport.nextPreset(after: cur)
            : CanvasViewport.previousPreset(before: cur)
        if abs(target - cur) < 0.001 { return }
        viewport.setZoom(
            target,
            anchor: anchor,
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
    }

    private func schedulePreviewRefresh() {
        refreshRenderedImages()
    }

    private func refreshRenderedImages() {
        var unframedDoc = document
        unframedDoc.items = []
        unframedDoc.backgroundStyle = BackgroundStyle(
            windowBackdropMode: document.backgroundStyle.windowBackdropMode,
            fillStyle: .none,
            padding: 0,
            cornerRadius: 0,
            shadowIntensity: 0
        )
        let rawSource: CGImage?
        if record.manifest.hasIsolatedWindowLayer && document.backgroundStyle.windowBackdropMode != .originalDesktop {
            rawSource = BundleStore.shared.loadCGImage(at: record.isolatedWindowImageURL)
        } else {
            rawSource = BundleStore.shared.loadCGImage(at: record.compositeImageURL)
        }
        if let rawSource {
            self.workingBaseImage = AnnotationRenderer.render(baseImage: rawSource, isIsolatedWindow: false, document: unframedDoc)
        }
        self.renderedComposite = AnnotationRenderer.render(
            record: record,
            document: document,
            addHairlineBorder: AppSettings.shared.add1pxScreenshotBorder
        )
        viewport.clampOffset(
            imagePixelSize: compositePixelSize,
            backingScale: backingScale,
            viewportSize: canvasViewportSize
        )
    }
}

// MARK: - Top-Only Workbench Layout (Zero Right Sidebar)

private struct AnnotateWorkbenchView: View {
    @ObservedObject var vm: AnnotateEditorViewModel
    let onPin: () -> Void
    let onDone: () -> Void
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var settings = AppSettings.shared

    @State private var showColorPopover = false
    @State private var showExportPopover = false
    @State private var showTextPrompt = false
    @State private var editingTextItemID: UUID?
    @State private var pendingTextPoint: CGPoint = .zero
    @State private var draftTextContent: String = ""
    @State private var newPresetName: String = ""

    var body: some View {
        let _ = l10n.revision
        VStack(spacing: 0) {
            mainThreeZoneToolbar
            Divider()

            if vm.contextCategory != .none {
                contextualSubToolbar
                Divider()
            }

            if vm.showBackgroundDrawer {
                backgroundCollapsibleDrawer
                Divider()
            }

            canvasFullViewport
        }
        .sheet(isPresented: $showTextPrompt) {
            textEditorSheet
        }
    }

    // MARK: - 1. Three-Zone Main Top Toolbar

    private var mainThreeZoneToolbar: some View {
        HStack(spacing: 10) {
            // LEFT ZONE: Delivery Actions (Done, Copy, Save/Export Popover, Pin)
            HStack(spacing: 6) {
                Button(l10n.tr(.actionDone)) {
                    onDone()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                CopySplitToolbarButton(
                    copyTitle: l10n.tr(.actionCopy),
                    copyAndCloseTitle: l10n.tr(.actionCopyToClipboard),
                    onCopyOnly: {
                        vm.copyToClipboardNow()
                    },
                    onCopyAndClose: {
                        vm.copyToClipboardAndClose()
                    }
                )

                Button {
                    showExportPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.down")
                        Text(l10n.tr(.actionSave))
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                    }
                    .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .popover(isPresented: $showExportPopover, arrowEdge: .bottom) {
                    exportOptionsPopover
                }

                Button {
                    onPin()
                } label: {
                    Image(systemName: "pin")
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.bordered)
                .lshotTooltip(l10n.tr(.actionPin))
            }

            Spacer(minLength: 4)

            // CENTER ZONE: Compact Drawing & Canvas Tools with Single-Key Shortcut Hints
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    toolButton(.cropExpand, icon: "crop", title: l10n.tr(.toolCropExpand), shortcut: "K")

                    Button {
                        withAnimation(.spring(response: 0.18, dampingFraction: 0.85)) {
                            vm.showBackgroundDrawer.toggle()
                        }
                    } label: {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.system(size: 13.5, weight: .semibold))
                            .frame(width: 30, height: 28)
                            .background(vm.showBackgroundDrawer ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                            .foregroundStyle(vm.showBackgroundDrawer ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .lshotTooltip(l10n.tr(.toolBackground), shortcut: "B")

                    Divider().frame(height: 20).padding(.horizontal, 3)

                    toolButton(.select, icon: "cursorarrow", title: l10n.tr(.toolSelect), shortcut: "V")
                    toolButton(.arrow, icon: "arrow.up.right", title: l10n.tr(.toolArrow), shortcut: "A", isActiveOverride: [.arrow, .curvedArrow, .doubleArrow].contains(vm.activeTool))

                    Button {
                        vm.selectedItemID = nil
                        vm.activeTool = .rectangle
                        vm.shapeFillMode = .outline
                    } label: {
                        toolIcon("rectangle", active: vm.activeTool == .rectangle && vm.shapeFillMode == .outline)
                    }
                    .buttonStyle(.plain)
                    .lshotTooltip(l10n.tr(.toolRectangle), shortcut: "R")

                    Button {
                        vm.selectedItemID = nil
                        vm.activeTool = .filledRectangle
                        if vm.shapeFillMode == .outline { vm.shapeFillMode = .highlightTint }
                    } label: {
                        toolIcon("rectangle.inset.filled", active: vm.activeTool == .filledRectangle || (vm.activeTool == .rectangle && vm.shapeFillMode != .outline))
                    }
                    .buttonStyle(.plain)
                    .lshotTooltip("\(l10n.tr(.shapeStyleHighlight)) / \(l10n.tr(.toolFilledRectangle))", shortcut: "F")

                    toolButton(.ellipse, icon: "circle", title: l10n.tr(.toolEllipse), shortcut: "E")
                    toolButton(.line, icon: "line.diagonal", title: l10n.tr(.toolLine), shortcut: "L")
                    toolButton(.text, icon: "textformat", title: l10n.tr(.toolText), shortcut: "T")
                    toolButton(
                        .redactPixelate,
                        icon: "checkerboard.rectangle",
                        title: l10n.tr(.toolRedactPixelate),
                        shortcut: "P",
                        isActiveOverride: [.redactPixelate, .redactBlur, .redactSolid].contains(vm.activeTool)
                    )
                    toolButton(.spotlight, icon: "flashlight.on.fill", title: l10n.tr(.toolSpotlight), shortcut: "H")
                    toolButton(.stepCounter, icon: "1.circle.fill", title: l10n.tr(.toolStepCounter), shortcut: "C")
                    toolButton(.pen, icon: "scribble", title: l10n.tr(.toolPen), shortcut: "D")
                    toolButton(.highlighter, icon: "highlighter", title: l10n.tr(.toolHighlighter), shortcut: "M")
                    toolButton(.loupe, icon: "plus.magnifyingglass", title: l10n.tr(.toolLoupe))

                    Button {
                        vm.importStickerOverlay()
                    } label: {
                        toolIcon("photo.badge.plus", active: false)
                    }
                    .buttonStyle(.plain)
                    .lshotTooltip(l10n.tr(.toolStickerImage))

                    Button {
                        vm.runSmartAutoRedact()
                    } label: {
                        Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                            .font(.system(size: 13.5, weight: .semibold))
                            .frame(width: 30, height: 28)
                            .background(Color.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 7))
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain)
                    .lshotTooltip(l10n.tr(.toolSmartAutoRedact))
                }
            }

            Spacer(minLength: 4)

            // RIGHT ZONE: Color · Transform | Duplicate · Delete | Undo · Redo (fixed width, never reflows)
            HStack(spacing: 6) {
                Button {
                    showColorPopover.toggle()
                } label: {
                    Circle()
                        .fill(Color(nsColor: vm.strokeColor.nsColor))
                        .frame(width: 22, height: 22)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.30), lineWidth: 1.5))
                        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
                }
                .buttonStyle(.plain)
                .lshotTooltip(l10n.tr(.annotateColorPicker))
                .popover(isPresented: $showColorPopover, arrowEdge: .bottom) {
                    colorPickerPopover
                }

                Menu {
                    Button { vm.rotateCounterClockwise() } label: { Label(l10n.tr(.toolRotateLeft), systemImage: "rotate.left") }
                    Button { vm.rotateClockwise() } label: { Label(l10n.tr(.toolRotateRight), systemImage: "rotate.right") }
                    Divider()
                    Button { vm.toggleFlipHorizontal() } label: { Label(l10n.tr(.toolFlipHorizontal), systemImage: "arrow.left.and.right") }
                    Button { vm.toggleFlipVertical() } label: { Label(l10n.tr(.toolFlipVertical), systemImage: "arrow.up.and.down") }
                    Divider()
                    Button { vm.expandCanvasOutward(by: 64) } label: { Label(l10n.tr(.toolCropExpand), systemImage: "arrow.up.left.and.arrow.down.right") }
                } label: {
                    Image(systemName: "crop.rotate")
                        .frame(width: 24, height: 22)
                }
                .menuStyle(.borderlessButton)
                .frame(width: 32)
                .lshotTooltip(l10n.tr(.toolRotateRight))

                Divider().frame(height: 18)

                let hasSelection = vm.selectedItemID != nil

                Button { vm.duplicateSelectedItem() } label: {
                    Image(systemName: "plus.square.on.square")
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(!hasSelection)
                .opacity(hasSelection ? 1.0 : 0.35)
                .lshotTooltip(l10n.tr(.actionDuplicate), shortcut: "⌘D")

                Button { vm.deleteSelectedItem() } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(hasSelection ? Color.red : Color.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(!hasSelection)
                .opacity(hasSelection ? 1.0 : 0.35)
                .lshotTooltip(l10n.tr(.actionDelete), shortcut: "⌫")

                Divider().frame(height: 18)

                Button { vm.undo() } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(!vm.canUndo)
                .lshotTooltip(l10n.tr(.actionUndo), shortcut: "⌘Z")

                Button { vm.redo() } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(!vm.canRedo)
                .lshotTooltip(l10n.tr(.actionRedo), shortcut: "⌘⇧Z")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - 2. Dynamic Contextual Sub-Toolbar (Adapts to Active Tool or Selected Item)

    private var contextualSubToolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                switch vm.contextCategory {
                case .arrow:
                    HStack(spacing: 4) {
                        stylePill(
                            title: l10n.tr(.arrowStyleTapered),
                            icon: "location.north.line.fill",
                            active: vm.arrowBodyStyle == .tapered && !vm.arrowPresetCurved && !vm.arrowPresetDoubleHeaded
                        ) {
                            vm.activeTool = .arrow
                            vm.selectArrowVariant(body: .tapered, curved: false, doubleHeaded: false)
                        }
                        stylePill(
                            title: l10n.tr(.arrowStyleClassic),
                            icon: "arrow.up.right",
                            active: vm.arrowBodyStyle == .classic && !vm.arrowPresetCurved && !vm.arrowPresetDoubleHeaded
                        ) {
                            vm.activeTool = .arrow
                            vm.selectArrowVariant(body: .classic, curved: false, doubleHeaded: false)
                        }
                        stylePill(
                            title: l10n.tr(.arrowStyleCurved),
                            icon: "arrow.turn.right.up",
                            active: vm.arrowPresetCurved
                        ) {
                            vm.activeTool = .curvedArrow
                            vm.selectArrowVariant(body: vm.arrowBodyStyle, curved: true, doubleHeaded: false)
                        }
                        stylePill(
                            title: l10n.tr(.arrowStyleDouble),
                            icon: "arrow.left.and.right",
                            active: vm.arrowPresetDoubleHeaded
                        ) {
                            vm.activeTool = .doubleArrow
                            vm.selectArrowVariant(body: vm.arrowBodyStyle, curved: vm.arrowPresetCurved, doubleHeaded: true)
                        }
                    }
                    Divider().frame(height: 18)
                    strokeThicknessControls
                    Divider().frame(height: 18)
                    shadowTogglePill

                case let .shape(isEllipse):
                    HStack(spacing: 4) {
                        stylePill(title: l10n.tr(.shapeStyleOutline), icon: isEllipse ? "circle" : "rectangle", active: vm.shapeFillMode == .outline) {
                            vm.updateShapeFillMode(.outline)
                        }
                        stylePill(title: l10n.tr(.shapeStyleHighlight), icon: isEllipse ? "circle.inset.filled" : "rectangle.inset.filled", active: vm.shapeFillMode == .highlightTint) {
                            vm.updateShapeFillMode(.highlightTint)
                        }
                        stylePill(title: l10n.tr(.shapeStyleFilled), icon: isEllipse ? "circle.fill" : "rectangle.fill", active: vm.shapeFillMode == .solid) {
                            vm.updateShapeFillMode(.solid)
                        }
                    }
                    if !isEllipse {
                        Divider().frame(height: 18)
                        HStack(spacing: 6) {
                            Text(l10n.tr(.bgCornerRadius)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                            Slider(value: Binding(
                                get: { vm.shapeCornerRadius },
                                set: { vm.updateShapeCornerRadius($0) }
                            ), in: 0...36)
                            .frame(width: 96)
                            Text("\(Int(vm.shapeCornerRadius))pt").font(.system(size: 11, design: .monospaced)).frame(width: 34, alignment: .trailing)
                        }
                    }
                    if vm.shapeFillMode != .solid {
                        Divider().frame(height: 18)
                        dashPatternControls
                        Divider().frame(height: 18)
                        strokeThicknessControls
                    }
                    Divider().frame(height: 18)
                    shadowTogglePill

                case let .lineOrPen(supportsDash):
                    if supportsDash {
                        dashPatternControls
                        Divider().frame(height: 18)
                    }
                    strokeThicknessControls
                    if supportsDash {
                        Divider().frame(height: 18)
                        shadowTogglePill
                    }

                case .redact:
                    HStack(spacing: 4) {
                        stylePill(title: l10n.tr(.redactStyleSecurePixelate), icon: "lock.shield", active: vm.redactStyle == .securePixelate) {
                            vm.activeTool = .redactPixelate
                            vm.updateRedactStyle(.securePixelate)
                        }
                        stylePill(title: l10n.tr(.redactStylePixelate), icon: "checkerboard.rectangle", active: vm.redactStyle == .pixelate) {
                            vm.activeTool = .redactPixelate
                            vm.updateRedactStyle(.pixelate)
                        }
                        stylePill(title: l10n.tr(.redactStyleSecureBlur), icon: "aqi.medium", active: vm.redactStyle == .secureBlur) {
                            vm.activeTool = .redactBlur
                            vm.updateRedactStyle(.secureBlur)
                        }
                        stylePill(title: l10n.tr(.redactStyleSmoothBlur), icon: "drop.halffull", active: vm.redactStyle == .smoothBlur) {
                            vm.activeTool = .redactBlur
                            vm.updateRedactStyle(.smoothBlur)
                        }
                        stylePill(title: l10n.tr(.redactStyleSolid), icon: "rectangle.fill", active: vm.redactStyle == .solid) {
                            vm.activeTool = .redactSolid
                            vm.updateRedactStyle(.solid)
                        }
                    }
                    if vm.redactStyle != .solid {
                        Divider().frame(height: 18)
                        HStack(spacing: 8) {
                            Text(l10n.tr(.redactIntensityLabel))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Slider(value: Binding(
                                get: { vm.redactIntensity },
                                set: { vm.updateRedactIntensity($0) }
                            ), in: 0.10...1.0)
                            .frame(width: 148)
                            Text("\(Int(round(vm.redactIntensity * 100)))%")
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .frame(width: 40, alignment: .trailing)
                        }
                    }

                case .text:
                    HStack(spacing: 4) {
                        stylePill(title: l10n.tr(.textStylePill), icon: "rectangle.fill", active: vm.textBoxStyle == .pillSolid) {
                            vm.updateTextBoxStyle(.pillSolid)
                        }
                        stylePill(title: l10n.tr(.textStyleTranslucent), icon: "rectangle.lefthalf.inset.filled", active: vm.textBoxStyle == .pillTranslucent) {
                            vm.updateTextBoxStyle(.pillTranslucent)
                        }
                        stylePill(title: l10n.tr(.textStyleOutlined), icon: "a.square", active: vm.textBoxStyle == .outlined) {
                            vm.updateTextBoxStyle(.outlined)
                        }
                        stylePill(title: l10n.tr(.textStylePlain), icon: "textformat", active: vm.textBoxStyle == .plain) {
                            vm.updateTextBoxStyle(.plain)
                        }
                    }
                    Divider().frame(height: 18)
                    HStack(spacing: 8) {
                        Text(l10n.tr(.annotateFontSize)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                        Slider(value: Binding(
                            get: { vm.fontSize },
                            set: { vm.updateFontSize($0) }
                        ), in: 12...64)
                        .frame(width: 120)
                        Text("\(Int(vm.fontSize))pt").font(.system(size: 11, design: .monospaced)).frame(width: 38, alignment: .trailing)
                    }
                    if let item = vm.selectedItem, case let .text(origin, existingText, _, _, _, _) = item.payload {
                        Divider().frame(height: 18)
                        Button(l10n.tr(.textEditPromptTitle)) {
                            editingTextItemID = item.id
                            pendingTextPoint = origin
                            draftTextContent = existingText
                            showTextPrompt = true
                        }
                        .controlSize(.small)
                    }

                case .stepCounter:
                    HStack(spacing: 4) {
                        stylePill(title: l10n.tr(.counterStyleNumbers), icon: "1.circle", active: !vm.useLetterSteps) {
                            vm.pushUndoSnapshot()
                            vm.updateStepCounterStyle(useLetters: false)
                        }
                        stylePill(title: l10n.tr(.counterStyleLetters), icon: "a.circle", active: vm.useLetterSteps) {
                            vm.pushUndoSnapshot()
                            vm.updateStepCounterStyle(useLetters: true)
                        }
                    }
                    Divider().frame(height: 18)
                    HStack(spacing: 8) {
                        Text(l10n.tr(.counterSizeLabel)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                        Slider(value: Binding(
                            get: { vm.stepCounterRadius },
                            set: { vm.updateStepCounterStyle(radius: $0) }
                        ), in: 14...44)
                        .frame(width: 110)
                    }
                    Divider().frame(height: 18)
                    shadowTogglePill
                    Divider().frame(height: 18)
                    stylePill(title: l10n.tr(.counterReset), icon: "arrow.counterclockwise", active: false) {
                        vm.resetStepCounters()
                    }
                    .disabled(!vm.hasStepCounters)
                    .opacity(vm.hasStepCounters ? 1.0 : 0.4)

                case .spotlight:
                    HStack(spacing: 4) {
                        stylePill(title: l10n.tr(.toolRectangle), icon: "rectangle", active: !vm.spotlightIsEllipse) {
                            vm.pushUndoSnapshot()
                            vm.updateSpotlight(isEllipse: false)
                        }
                        stylePill(title: l10n.tr(.toolEllipse), icon: "circle", active: vm.spotlightIsEllipse) {
                            vm.pushUndoSnapshot()
                            vm.updateSpotlight(isEllipse: true)
                        }
                    }
                    Divider().frame(height: 18)
                    HStack(spacing: 8) {
                        Text(l10n.tr(.spotlightDimLabel)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                        Slider(value: Binding(
                            get: { vm.spotlightDimOpacity },
                            set: { vm.updateSpotlight(dimOpacity: $0) }
                        ), in: 0.25...0.85)
                        .frame(width: 130)
                        Text("\(Int(round(vm.spotlightDimOpacity * 100)))%")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 38, alignment: .trailing)
                    }

                case .loupe:
                    HStack(spacing: 8) {
                        Text(l10n.tr(.loupeMagnificationLabel)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                        Slider(value: Binding(
                            get: { vm.loupeMagnification },
                            set: { vm.updateLoupeMagnification($0) }
                        ), in: 1.5...4.0)
                        .frame(width: 130)
                        Text(String(format: "%.1fx", vm.loupeMagnification))
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    }
                    Divider().frame(height: 18)
                    shadowTogglePill

                case .none:
                    EmptyView()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
        .background(.ultraThinMaterial)
    }

    private var strokeThicknessControls: some View {
        let presets: [(String, CGFloat, Double)] = [
            ("S", 4, 2.5),
            ("M", 7, 4.5),
            ("L", 10, 8.0),
            ("XL", 13, 13.0)
        ]
        return HStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(presets, id: \.0) { label, dotDia, widthVal in
                    let isNear = abs(vm.strokeWidth - widthVal) < 1.1
                    Button {
                        vm.updateStrokeWidth(widthVal, recordUndo: true)
                    } label: {
                        Circle()
                            .fill(isNear ? Color.white : Color.primary)
                            .frame(width: dotDia, height: dotDia)
                            .frame(width: 24, height: 22)
                            .background(isNear ? Color.accentColor : Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .lshotTooltip("\(l10n.tr(.annotateStrokeWidth)): \(label)")
                }
            }

            Slider(value: Binding(
                get: { vm.strokeWidth },
                set: { vm.updateStrokeWidth($0, recordUndo: false) }
            ), in: 1.0...24.0)
            .frame(width: 96)

            Text(String(format: "%.0fpt", vm.strokeWidth))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 32, alignment: .trailing)
        }
    }

    private var dashPatternControls: some View {
        HStack(spacing: 4) {
            stylePill(title: l10n.tr(.lineStyleSolid), icon: "minus", active: vm.dashPattern == .solid) {
                vm.updateDashPattern(.solid)
            }
            stylePill(title: l10n.tr(.lineStyleDashed), icon: "ellipsis.rectangle", active: vm.dashPattern == .dashed) {
                vm.updateDashPattern(.dashed)
            }
            stylePill(title: l10n.tr(.lineStyleDotted), icon: "ellipsis", active: vm.dashPattern == .dotted) {
                vm.updateDashPattern(.dotted)
            }
        }
    }

    private var shadowTogglePill: some View {
        stylePill(
            title: l10n.tr(.annotateObjectShadow),
            icon: vm.drawObjectShadow ? "square.stack.3d.down.right.fill" : "square.stack.3d.down.right",
            active: vm.drawObjectShadow
        ) {
            vm.updateObjectShadow(!vm.drawObjectShadow)
        }
    }

    // MARK: - 3. On-Demand Collapsible Background & Brand Presets Bar (Toggled via `B`)

    private var backgroundCollapsibleDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if vm.record.manifest.hasIsolatedWindowLayer {
                    Picker("", selection: Binding(
                        get: { vm.document.backgroundStyle.windowBackdropMode },
                        set: { mode in
                            vm.pushUndoSnapshot()
                            vm.document.backgroundStyle.windowBackdropMode = mode
                            if mode == .styled, case .none = vm.document.backgroundStyle.fillStyle {
                                vm.document.backgroundStyle.fillStyle = .gradient(.oceanBreeze)
                                if vm.document.backgroundStyle.padding < 16 {
                                    vm.document.backgroundStyle.padding = 56
                                }
                            }
                        }
                    )) {
                        Text(l10n.tr(.bgWindowModeOriginal)).tag(WindowBackdropMode.originalDesktop)
                        Text(l10n.tr(.bgWindowModeTransparent)).tag(WindowBackdropMode.transparent)
                        Text(l10n.tr(.bgWindowModeStyled)).tag(WindowBackdropMode.styled)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 270)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(GradientPresetID.allCases) { preset in
                            let stops = preset.gradientStops
                            RoundedRectangle(cornerRadius: 6)
                                .fill(LinearGradient(
                                    colors: stops.map { Color(nsColor: $0.nsColor) },
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ))
                                .frame(width: 30, height: 22)
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white.opacity(0.35), lineWidth: 1))
                                .onTapGesture {
                                    vm.pushUndoSnapshot()
                                    vm.document.backgroundStyle.windowBackdropMode = .styled
                                    vm.document.backgroundStyle.fillStyle = .gradient(preset)
                                    if vm.document.backgroundStyle.padding < 16 {
                                        vm.document.backgroundStyle.padding = 56
                                    }
                                }
                        }
                    }
                }

                Spacer()

                Picker(l10n.tr(.bgAspectRatio), selection: Binding(
                    get: { vm.document.backgroundStyle.aspectRatio },
                    set: { vm.document.backgroundStyle.aspectRatio = $0 }
                )) {
                    ForEach(AspectRatioPreset.allCases) { ratio in
                        Text(ratio == .auto ? l10n.tr(.bgRatioAuto) : ratio.rawValue).tag(ratio)
                    }
                }
                .frame(width: 125)
                .controlSize(.small)
            }

            HStack(spacing: 16) {
                compactSlider(l10n.tr(.bgPadding), value: Binding(
                    get: { vm.document.backgroundStyle.padding },
                    set: { vm.document.backgroundStyle.padding = $0 }
                ), range: 0...160)

                compactSlider(l10n.tr(.bgCornerRadius), value: Binding(
                    get: { vm.document.backgroundStyle.cornerRadius },
                    set: { vm.document.backgroundStyle.cornerRadius = $0 }
                ), range: 0...44)

                compactSlider(l10n.tr(.bgShadowIntensity), value: Binding(
                    get: { vm.document.backgroundStyle.shadowIntensity },
                    set: { vm.document.backgroundStyle.shadowIntensity = $0 }
                ), range: 0...0.95)

                Toggle(l10n.tr(.bgAutoBalanceInset), isOn: Binding(
                    get: { vm.document.backgroundStyle.autoBalanceInset },
                    set: {
                        vm.pushUndoSnapshot()
                        vm.document.backgroundStyle.autoBalanceInset = $0
                    }
                ))
                .font(.system(size: 11.5))

                Divider().frame(height: 18)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(settings.brandPresets) { preset in
                            Button(preset.localizedDisplayName) {
                                vm.pushUndoSnapshot()
                                vm.document.backgroundStyle = preset.style
                            }
                            .controlSize(.mini)
                        }
                    }
                }

                HStack(spacing: 4) {
                    TextField(l10n.tr(.bgSavePreset), text: $newPresetName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 96)
                        .controlSize(.small)
                    Button(l10n.tr(.actionSave)) {
                        let name = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty else { return }
                        settings.brandPresets.append(BrandPreset(customName: name, style: vm.document.backgroundStyle))
                        newPresetName = ""
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial)
    }

    // MARK: - Popovers & Full-Width Canvas

    private var colorPickerPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ColorPicker(
                    l10n.tr(.annotateColorPicker),
                    selection: Binding(
                        get: { Color(nsColor: vm.strokeColor.nsColor) },
                        set: { vm.updateStrokeColor(RGBAColor(nsColor: NSColor($0)), recordUndo: false) }
                    )
                )
                .labelsHidden()
                Text(vm.strokeColor.hexString)
                    .font(.system(size: 11.5, design: .monospaced))
                Spacer()
                Button(l10n.tr(.annotateAddSwatch)) {
                    if !settings.savedColorSwatches.contains(vm.strokeColor) {
                        settings.savedColorSwatches.append(vm.strokeColor)
                    }
                }
                .controlSize(.small)
            }

            LazyVGrid(columns: Array(repeating: GridItem(.fixed(24), spacing: 7), count: 7), spacing: 7) {
                ForEach(settings.savedColorSwatches, id: \.self) { col in
                    Circle()
                        .fill(Color(nsColor: col.nsColor))
                        .frame(width: 22, height: 22)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(vm.strokeColor == col ? 0.95 : 0.22), lineWidth: vm.strokeColor == col ? 2 : 1))
                        .onTapGesture {
                            vm.updateStrokeColor(col, recordUndo: true)
                        }
                }
            }
        }
        .padding(14)
        .frame(width: 246)
    }

    private var exportOptionsPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(l10n.tr(.exportFormatLabel), selection: $vm.exportFormat) {
                ForEach(ExportImageFormat.allCases) { fmt in
                    Text(fmt.displayName).tag(fmt)
                }
            }

            if vm.exportFormat == .jpeg || vm.exportFormat == .webp || vm.exportFormat == .heic {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(l10n.tr(.exportJPEGQuality)).font(.caption)
                        Spacer()
                        Text("\(Int(vm.jpegQuality * 100))%").font(.caption.monospacedDigit())
                    }
                    Slider(value: $vm.jpegQuality, in: 0.15...1.0)
                }
            }

            Text(l10n.tr(.exportEstimatedSizeFormat, vm.estimatedExportSizeText))
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            HStack {
                Button(l10n.tr(.exportSaveProjectBundle)) {
                    showExportPopover = false
                    vm.exportProjectBundle()
                }
                .controlSize(.small)
                Spacer()
                Button(l10n.tr(.actionSaveAs)) {
                    showExportPopover = false
                    vm.exportToDisk()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 268)
    }

    private var textEditorSheet: some View {
        VStack(spacing: 14) {
            Text(editingTextItemID == nil ? l10n.tr(.toolText) : l10n.tr(.textEditPromptTitle))
                .font(.headline)
            TextField("", text: $draftTextContent)
                .textFieldStyle(.roundedBorder)
                .frame(width: 320)
            HStack {
                Button(l10n.tr(.actionCancel)) {
                    editingTextItemID = nil
                    draftTextContent = ""
                    showTextPrompt = false
                }
                Button(l10n.tr(.actionConfirm)) {
                    let trimmed = draftTextContent.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        vm.pushUndoSnapshot()
                        let pill: RGBAColor? = (vm.textBoxStyle == .pillSolid || vm.textBoxStyle == .pillTranslucent) ? vm.strokeColor : nil
                        let fg: RGBAColor = (vm.textBoxStyle == .pillSolid || vm.textBoxStyle == .pillTranslucent) ? .white : vm.strokeColor

                        if let editID = editingTextItemID,
                           let idx = vm.document.items.firstIndex(where: { $0.id == editID }),
                           case let .text(orig, _, fs, _, _, _) = vm.document.items[idx].payload {
                            vm.document.items[idx].textBoxStyle = vm.textBoxStyle
                            vm.document.items[idx].payload = .text(
                                origin: orig,
                                text: trimmed,
                                fontSize: fs,
                                textColor: fg,
                                pillFill: pill,
                                hasOutline: vm.textBoxStyle == .outlined
                            )
                        } else {
                            let item = AnnotationItem(
                                payload: .text(
                                    origin: pendingTextPoint,
                                    text: trimmed,
                                    fontSize: vm.fontSize * 2.0,
                                    textColor: fg,
                                    pillFill: pill,
                                    hasOutline: vm.textBoxStyle == .outlined
                                ),
                                textBoxStyle: vm.textBoxStyle,
                                hasShadow: vm.drawObjectShadow
                            )
                            vm.document.items.append(item)
                            vm.selectedItemID = item.id
                        }
                    }
                    editingTextItemID = nil
                    draftTextContent = ""
                    showTextPrompt = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }

    private var canvasFullViewport: some View {
        VStack(spacing: 0) {
            if let banner = vm.smartRedactStatus {
                HStack {
                    Image(systemName: "checkmark.shield.fill").foregroundStyle(.orange)
                    Text(banner).font(.system(size: 12, weight: .medium))
                    Spacer()
                    Button(l10n.tr(.actionClose)) { vm.smartRedactStatus = nil }
                        .buttonStyle(.borderless)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.12))
            }

            AnnotateInteractiveCanvasRepresentable(
                vm: vm,
                onRequestNewTextAtPixelPoint: { clickPoint in
                    editingTextItemID = nil
                    pendingTextPoint = clickPoint
                    draftTextContent = ""
                    showTextPrompt = true
                },
                onRequestEditExistingText: { itemID, origin, existing in
                    editingTextItemID = itemID
                    pendingTextPoint = origin
                    draftTextContent = existing
                    showTextPrompt = true
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .underPageBackgroundColor))
            .overlay(alignment: .bottomTrailing) {
                CanvasZoomPill(vm: vm)
                    .padding(14)
            }
        }
    }

    // MARK: - Subview Helpers

    private func toolButton(_ kind: AnnotationToolKind, icon: String, title: String, shortcut: String? = nil, isActiveOverride: Bool? = nil) -> some View {
        let selected = isActiveOverride ?? (vm.activeTool == kind)
        return Button {
            if vm.activeTool != kind {
                vm.selectedItemID = nil
            }
            vm.activeTool = kind
        } label: {
            toolIcon(icon, active: selected)
        }
        .buttonStyle(.plain)
        .lshotTooltip(title, shortcut: shortcut)
    }

    private func toolIcon(_ icon: String, active: Bool) -> some View {
        Image(systemName: icon)
            .font(.system(size: 13.5, weight: .semibold))
            .frame(width: 30, height: 28)
            .background(active ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .foregroundStyle(active ? Color.white : Color.primary)
    }

    private func stylePill(title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                Text(title).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(active ? Color.accentColor : Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(active ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func compactSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 5) {
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            Slider(value: value, in: range).frame(width: 84)
        }
    }
}

// MARK: - Floating Bottom-Right Canvas Zoom Pill

private struct CanvasZoomPill: View {
    @ObservedObject var vm: AnnotateEditorViewModel
    @ObservedObject private var l10n = LocalizationManager.shared

    var body: some View {
        let _ = l10n.revision
        HStack(spacing: 4) {
            Button {
                vm.zoomOut()
            } label: {
                Image(systemName: "minus.magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .lshotTooltip(l10n.tr(.zoomOut), shortcut: "⌘−")
            .keyboardShortcut("-", modifiers: .command)

            Menu {
                ForEach(CanvasViewport.presets, id: \.self) { preset in
                    Button("\(Int((preset * 100).rounded()))%") {
                        vm.setZoomPreset(preset)
                    }
                }
                Divider()
                Button(l10n.tr(.zoomFitWindow)) {
                    vm.zoomToFitWindow()
                }
                Button(l10n.tr(.zoomFitWidth)) {
                    vm.zoomToFitWidth()
                }
                Button(l10n.tr(.zoomActualSize)) {
                    vm.zoomToActualSize()
                }
            } label: {
                Text(vm.zoomPercentLabel)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .frame(minWidth: 46)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Button {
                vm.zoomIn()
            } label: {
                Image(systemName: "plus.magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .lshotTooltip(l10n.tr(.zoomIn), shortcut: "⌘+")
            .keyboardShortcut("=", modifiers: .command)

            Divider()
                .frame(height: 14)
                .padding(.horizontal, 2)

            Button {
                vm.zoomToFitWindow()
            } label: {
                Image(systemName: "arrow.up.left.and.down.right.magnifyingglass")
                    .font(.system(size: 11.5, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .lshotTooltip(l10n.tr(.zoomFitWindow), shortcut: "⌘0")
            .keyboardShortcut("0", modifiers: .command)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 3)
        .background {
            Group {
                Button("") { vm.zoomIn() }
                    .keyboardShortcut("+", modifiers: .command)
                Button("") { vm.zoomToActualSize() }
                    .keyboardShortcut("1", modifiers: .command)
            }
            .opacity(0)
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

// MARK: - Interactive AppKit Canvas with White Control Handles & Single-Key Shortcuts (ADR-17)

private struct AnnotateInteractiveCanvasRepresentable: NSViewRepresentable {
    @ObservedObject var vm: AnnotateEditorViewModel
    let onRequestNewTextAtPixelPoint: (CGPoint) -> Void
    let onRequestEditExistingText: (UUID, CGPoint, String) -> Void

    func makeNSView(context: Context) -> AnnotateCanvasNSView {
        let v = AnnotateCanvasNSView()
        v.vm = vm
        v.onRequestNewTextAtPixelPoint = onRequestNewTextAtPixelPoint
        v.onRequestEditExistingText = onRequestEditExistingText
        return v
    }

    func updateNSView(_ nsView: AnnotateCanvasNSView, context: Context) {
        nsView.vm = vm
        nsView.needsDisplay = true
    }
}

private final class AnnotateCanvasNSView: NSView {
    private enum HandleHit {
        case arrowStart
        case arrowMidpoint
        case arrowEnd
        case lineStart
        case lineEnd
        case boxResize(CanvasResizeHandle, initialRect: CGRect)
        case counterTail
        case loupeRadius
    }

    weak var vm: AnnotateEditorViewModel?
    var onRequestNewTextAtPixelPoint: ((CGPoint) -> Void)?
    var onRequestEditExistingText: ((UUID, CGPoint, String) -> Void)?

    private var dragStartPx: CGPoint?
    private var lastDragPx: CGPoint?
    private var activeDraftIndex: Int?
    private var isMovingExistingItem = false
    private var activeHandleDrag: HandleHit?
    private var isSpaceHeld = false
    private var isDragPanning = false
    private var lastPanViewPt: CGPoint?
    private var cmdScrollAccumulator: CGFloat = 0
    private var hoveredScrollAxis: CanvasScrollAxis?
    private var scrollDrag: (axis: CanvasScrollAxis, grab: CGFloat)?
    private var hoverTrackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reportViewportSizeAsync()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reportViewportSizeAsync()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredScrollAxis != nil {
            hoveredScrollAxis = nil
            needsDisplay = true
        }
        super.mouseExited(with: event)
    }

    override func resignFirstResponder() -> Bool {
        isSpaceHeld = false
        isDragPanning = false
        lastPanViewPt = nil
        cmdScrollAccumulator = 0
        scrollDrag = nil
        return super.resignFirstResponder()
    }

    private func reportViewportSizeAsync() {
        let avail = bounds.insetBy(dx: 24, dy: 24).size
        guard avail.width > 1, avail.height > 1 else { return }
        DispatchQueue.main.async { [weak self] in
            self?.vm?.updateCanvasViewportSize(avail)
        }
    }

    // MARK: - Zoomable Viewport & Bidirectional Coordinate Mapping

    private func viewportAnchor(for viewPt: CGPoint) -> CGPoint? {
        let avail = bounds.insetBy(dx: 24, dy: 24)
        guard avail.width > 10 && avail.height > 10 else { return nil }
        return CGPoint(
            x: viewPt.x - avail.minX,
            y: avail.maxY - viewPt.y
        )
    }

    override func magnify(with event: NSEvent) {
        guard let vm else { return }
        let viewPt = convert(event.locationInWindow, from: nil)
        guard let anchor = viewportAnchor(for: viewPt) else { return }
        let factor = max(0.1, 1.0 + Double(event.magnification))
        vm.zoom(byFactor: factor, anchor: anchor)
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        guard let vm else { return }
        if event.modifierFlags.contains(.command) {
            handleCommandScrollZoom(event, vm: vm)
            return
        }
        let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
        let dx = event.scrollingDeltaX * multiplier
        let dy = event.scrollingDeltaY * multiplier
        vm.pan(by: CGSize(width: -dx, height: -dy))
        needsDisplay = true
    }

    private func handleCommandScrollZoom(_ event: NSEvent, vm: AnnotateEditorViewModel) {
        let rawY = event.scrollingDeltaY
        let raw = rawY != 0 ? rawY : event.scrollingDeltaX
        let dy = event.isDirectionInvertedFromDevice ? -raw : raw
        let viewPt = convert(event.locationInWindow, from: nil)
        guard let anchor = viewportAnchor(for: viewPt) else { return }

        if !event.hasPreciseScrollingDeltas {
            if dy != 0 {
                vm.stepZoom(zoomIn: dy > 0, anchor: anchor)
                needsDisplay = true
            }
            return
        }

        if !event.momentumPhase.isEmpty { return }
        if event.phase == .began {
            cmdScrollAccumulator = 0
        }
        cmdScrollAccumulator += dy
        if abs(cmdScrollAccumulator) >= 30 {
            let shouldZoomIn = cmdScrollAccumulator > 0
            cmdScrollAccumulator = 0
            vm.stepZoom(zoomIn: shouldZoomIn, anchor: anchor)
            needsDisplay = true
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            cmdScrollAccumulator = 0
        }
    }

    // MARK: - Custom Overlay Scrollbars Geometry

    private func scrollbarLayout(_ axis: CanvasScrollAxis) -> (track: CGRect, thumb: CGRect)? {
        guard let vm else { return nil }
        let avail = bounds.insetBy(dx: 24, dy: 24).size
        guard avail.width > 10 && avail.height > 10 else { return nil }
        let content = vm.viewport.displayedSize(
            imagePixelSize: vm.compositePixelSize,
            backingScale: vm.backingScale,
            viewportSize: avail
        )
        let hOver = content.width > avail.width + 0.5
        let vOver = content.height > avail.height + 0.5
        let isActive = (hoveredScrollAxis == axis) || (scrollDrag?.axis == axis)
        let thickness: CGFloat = isActive ? 10 : 6
        let margin: CGFloat = 3
        let cornerGap: CGFloat = 14

        switch axis {
        case .horizontal:
            let trackW = bounds.width - margin * 2 - (vOver ? cornerGap : 0)
            let track = CGRect(x: bounds.minX + margin, y: bounds.minY + margin, width: trackW, height: thickness)
            guard let thumbSpec = CanvasViewport.scrollThumb(
                trackLength: track.width,
                contentLength: content.width,
                viewportLength: avail.width,
                offset: vm.viewport.contentOffset.x
            ) else { return nil }
            let thumb = CGRect(x: track.minX + thumbSpec.start, y: track.minY, width: thumbSpec.length, height: thickness)
            return (track: track, thumb: thumb)

        case .vertical:
            let trackY = bounds.minY + margin + (hOver ? cornerGap : 0)
            let trackH = bounds.height - margin * 2 - (hOver ? cornerGap : 0)
            let track = CGRect(x: bounds.maxX - margin - thickness, y: trackY, width: thickness, height: trackH)
            guard let thumbSpec = CanvasViewport.scrollThumb(
                trackLength: track.height,
                contentLength: content.height,
                viewportLength: avail.height,
                offset: vm.viewport.contentOffset.y
            ) else { return nil }
            let thumbMaxY = track.maxY - thumbSpec.start
            let thumb = CGRect(x: track.minX, y: thumbMaxY - thumbSpec.length, width: thickness, height: thumbSpec.length)
            return (track: track, thumb: thumb)
        }
    }

    private func scrollbarHitZone(_ axis: CanvasScrollAxis) -> CGRect? {
        guard let layout = scrollbarLayout(axis) else { return nil }
        let hitSpan: CGFloat = 17
        switch axis {
        case .horizontal:
            return CGRect(x: layout.track.minX, y: bounds.minY, width: layout.track.width, height: hitSpan)
        case .vertical:
            return CGRect(x: bounds.maxX - hitSpan, y: layout.track.minY, width: hitSpan, height: layout.track.height)
        }
    }

    private func scrollAxis(at viewPt: CGPoint) -> CanvasScrollAxis? {
        if let vRect = scrollbarHitZone(.vertical), vRect.contains(viewPt) {
            return .vertical
        }
        if let hRect = scrollbarHitZone(.horizontal), hRect.contains(viewPt) {
            return .horizontal
        }
        return nil
    }

    private func positionAlongTrack(_ p: CGPoint, axis: CanvasScrollAxis, track: CGRect) -> CGFloat {
        switch axis {
        case .horizontal:
            return p.x - track.minX
        case .vertical:
            return track.maxY - p.y
        }
    }

    private func applyScrollDrag(at p: CGPoint) {
        guard let vm, let drag = scrollDrag, let layout = scrollbarLayout(drag.axis) else { return }
        let avail = bounds.insetBy(dx: 24, dy: 24).size
        let content = vm.viewport.displayedSize(
            imagePixelSize: vm.compositePixelSize,
            backingScale: vm.backingScale,
            viewportSize: avail
        )
        let pos = positionAlongTrack(p, axis: drag.axis, track: layout.track)
        let desiredStart = pos - drag.grab
        switch drag.axis {
        case .horizontal:
            let off = CanvasViewport.scrollOffset(
                forThumbStart: desiredStart,
                trackLength: layout.track.width,
                thumbLength: layout.thumb.width,
                contentLength: content.width,
                viewportLength: avail.width
            )
            vm.setScrollOffset(x: off)
        case .vertical:
            let off = CanvasViewport.scrollOffset(
                forThumbStart: desiredStart,
                trackLength: layout.track.height,
                thumbLength: layout.thumb.height,
                contentLength: content.height,
                viewportLength: avail.height
            )
            vm.setScrollOffset(y: off)
        }
        needsDisplay = true
    }

    private func displayedImageRect() -> CGRect {
        guard let vm, let img = vm.renderedComposite else { return .zero }
        let avail = bounds.insetBy(dx: 24, dy: 24)
        guard avail.width > 10 && avail.height > 10 else { return .zero }
        let imgPx = CGSize(width: CGFloat(img.width), height: CGFloat(img.height))
        let topLeftRect = vm.viewport.imageRect(
            imagePixelSize: imgPx,
            backingScale: vm.backingScale,
            viewportSize: avail.size
        )
        return CGRect(
            x: avail.minX + topLeftRect.minX,
            y: avail.maxY - topLeftRect.maxY,
            width: topLeftRect.width,
            height: topLeftRect.height
        )
    }

    private func viewPointToBasePixel(_ viewPt: CGPoint) -> CGPoint? {
        guard let vm, let base = vm.workingBaseImage, let comp = vm.renderedComposite else { return nil }
        let disp = displayedImageRect()
        guard disp.width > 1 && disp.height > 1 else { return nil }

        let normX = (viewPt.x - disp.minX) / disp.width
        let normTopY = (disp.maxY - viewPt.y) / disp.height
        let compPxX = normX * CGFloat(comp.width)
        let compPxY = normTopY * CGFloat(comp.height)

        let offsetX = CGFloat(comp.width - base.width) * 0.5
        let offsetY = CGFloat(comp.height - base.height) * 0.5
        return CGPoint(x: compPxX - offsetX, y: compPxY - offsetY)
    }

    private func basePixelToViewPoint(_ px: CGPoint) -> CGPoint? {
        guard let vm, let base = vm.workingBaseImage, let comp = vm.renderedComposite else { return nil }
        let disp = displayedImageRect()
        guard disp.width > 1 && disp.height > 1 && comp.width > 0 && comp.height > 0 else { return nil }

        let offsetX = CGFloat(comp.width - base.width) * 0.5
        let offsetY = CGFloat(comp.height - base.height) * 0.5
        let compPxX = px.x + offsetX
        let compPxY = px.y + offsetY

        let normX = compPxX / CGFloat(comp.width)
        let normTopY = compPxY / CGFloat(comp.height)
        return CGPoint(
            x: disp.minX + normX * disp.width,
            y: disp.maxY - normTopY * disp.height
        )
    }

    // MARK: - Canvas & White Control Handles Rendering

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.clip(to: bounds)
        defer { ctx.restoreGState() }

        let disp = displayedImageRect()
        guard let vm, let img = vm.renderedComposite, disp.width > 0 else { return }

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 18, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.25))
        ctx.setFillColor(CGColor(srgbRed: 0.15, green: 0.16, blue: 0.19, alpha: 1.0))
        ctx.fill(disp)
        ctx.restoreGState()

        let avail = bounds.insetBy(dx: 24, dy: 24)
        let effZoom = vm.viewport.effectiveZoom(
            imagePixelSize: CGSize(width: CGFloat(img.width), height: CGFloat(img.height)),
            backingScale: vm.backingScale,
            viewportSize: avail.size
        )

        ctx.saveGState()
        ctx.interpolationQuality = effZoom < 1.0 ? .high : .medium
        ctx.draw(img, in: disp)
        ctx.restoreGState()

        drawRedactionOutlines(in: ctx, items: vm.document.items)

        if let selected = vm.selectedItem {
            drawSelectionHandles(for: selected, in: ctx)
        }

        drawScrollbars(in: ctx)
    }

    private func drawRedactionOutlines(in ctx: CGContext, items: [AnnotationItem]) {
        for item in items {
            guard case let .redact(rect, style, _, _) = item.payload, style != .solid else { continue }
            let std = rect.standardized
            guard let tl = basePixelToViewPoint(CGPoint(x: std.minX, y: std.minY)),
                  let br = basePixelToViewPoint(CGPoint(x: std.maxX, y: std.maxY)) else { continue }
            let vRect = CGRect(
                x: min(tl.x, br.x),
                y: min(tl.y, br.y),
                width: abs(br.x - tl.x),
                height: abs(br.y - tl.y)
            )
            guard vRect.width >= 1, vRect.height >= 1 else { continue }

            ctx.saveGState()
            ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.55))
            ctx.setLineWidth(1.0)
            ctx.setLineDash(phase: 0, lengths: [])
            ctx.stroke(vRect.insetBy(dx: -1.0, dy: -1.0))

            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
            ctx.setLineWidth(1.0)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.stroke(vRect)
            ctx.restoreGState()
        }
    }

    private func drawScrollbars(in ctx: CGContext) {
        for axis in [CanvasScrollAxis.vertical, CanvasScrollAxis.horizontal] {
            guard let layout = scrollbarLayout(axis) else { continue }
            let isActive = (hoveredScrollAxis == axis) || (scrollDrag?.axis == axis)
            let thickness: CGFloat = isActive ? 10 : 6
            let radius = thickness * 0.5

            ctx.saveGState()
            if isActive {
                let trackPath = CGPath(roundedRect: layout.track, cornerWidth: radius, cornerHeight: radius, transform: nil)
                ctx.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.52, alpha: 0.14))
                ctx.addPath(trackPath)
                ctx.fillPath()
            }

            let thumbAlpha: CGFloat = isActive ? 0.78 : 0.55
            let thumbPath = CGPath(roundedRect: layout.thumb, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.setFillColor(CGColor(srgbRed: 0.42, green: 0.43, blue: 0.46, alpha: thumbAlpha))
            ctx.addPath(thumbPath)
            ctx.fillPath()

            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.35))
            ctx.setLineWidth(0.5)
            ctx.addPath(thumbPath)
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    private func drawSelectionHandles(for item: AnnotationItem, in ctx: CGContext) {
        let handles = handlePointsInView(for: item)
        let handleGray = CGColor(srgbRed: 0.28, green: 0.30, blue: 0.34, alpha: 1)
        ctx.saveGState()

        for (pt, isCurvatureMid) in handles {
            let r: CGFloat = isCurvatureMid ? 5.2 : 5.6
            let circle = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42))
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.fillEllipse(in: circle)
            ctx.restoreGState()

            ctx.setStrokeColor(handleGray)
            ctx.setLineWidth(1.6)
            ctx.strokeEllipse(in: circle)

            if isCurvatureMid {
                let inner = circle.insetBy(dx: 3.1, dy: 3.1)
                ctx.setFillColor(handleGray)
                ctx.fillEllipse(in: inner)
            }
        }
        ctx.restoreGState()
    }

    private func handlePointsInView(for item: AnnotationItem) -> [(CGPoint, Bool)] {
        switch item.payload {
        case let .arrow(s, cp, e, _, _, _):
            let midPx = AnnotationItem.arrowMidpointHandle(start: s, controlPoint: cp, end: e)
            return [
                basePixelToViewPoint(s).map { ($0, false) },
                basePixelToViewPoint(midPx).map { ($0, true) },
                basePixelToViewPoint(e).map { ($0, false) }
            ].compactMap { $0 }

        case let .shape(kind, s, e, _, _, _) where kind == .line:
            return [
                basePixelToViewPoint(s).map { ($0, false) },
                basePixelToViewPoint(e).map { ($0, false) }
            ].compactMap { $0 }

        case let .stepCounter(center, tail, _, _, _, radius):
            let tailPx = tail ?? CGPoint(x: center.x + radius * 0.95, y: center.y + radius * 0.95)
            return [basePixelToViewPoint(tailPx).map { ($0, true) }].compactMap { $0 }

        case let .loupe(center, radius, _, _):
            let rimPx = CGPoint(x: center.x + radius, y: center.y)
            return [basePixelToViewPoint(rimPx).map { ($0, false) }].compactMap { $0 }

        default:
            guard let r = item.resizableRect else { return [] }
            let ptsPx: [CGPoint] = [
                CGPoint(x: r.minX, y: r.minY),
                CGPoint(x: r.midX, y: r.minY),
                CGPoint(x: r.maxX, y: r.minY),
                CGPoint(x: r.maxX, y: r.midY),
                CGPoint(x: r.maxX, y: r.maxY),
                CGPoint(x: r.midX, y: r.maxY),
                CGPoint(x: r.minX, y: r.maxY),
                CGPoint(x: r.minX, y: r.midY)
            ]
            return ptsPx.compactMap { basePixelToViewPoint($0).map { ($0, false) } }
        }
    }

    private func hitTestHandle(atViewPoint vPt: CGPoint, for item: AnnotationItem) -> HandleHit? {
        let hitRadius: CGFloat = 10.5
        switch item.payload {
        case let .arrow(s, cp, e, _, _, _):
            if let sv = basePixelToViewPoint(s), hypot(vPt.x - sv.x, vPt.y - sv.y) <= hitRadius {
                return .arrowStart
            }
            if let ev = basePixelToViewPoint(e), hypot(vPt.x - ev.x, vPt.y - ev.y) <= hitRadius {
                return .arrowEnd
            }
            let midPx = AnnotationItem.arrowMidpointHandle(start: s, controlPoint: cp, end: e)
            if let mv = basePixelToViewPoint(midPx), hypot(vPt.x - mv.x, vPt.y - mv.y) <= hitRadius {
                return .arrowMidpoint
            }
            return nil

        case let .shape(kind, s, e, _, _, _) where kind == .line:
            if let sv = basePixelToViewPoint(s), hypot(vPt.x - sv.x, vPt.y - sv.y) <= hitRadius {
                return .lineStart
            }
            if let ev = basePixelToViewPoint(e), hypot(vPt.x - ev.x, vPt.y - ev.y) <= hitRadius {
                return .lineEnd
            }
            return nil

        case let .stepCounter(center, tail, _, _, _, radius):
            let tailPx = tail ?? CGPoint(x: center.x + radius * 0.95, y: center.y + radius * 0.95)
            if let tv = basePixelToViewPoint(tailPx), hypot(vPt.x - tv.x, vPt.y - tv.y) <= hitRadius {
                return .counterTail
            }
            return nil

        case let .loupe(center, radius, _, _):
            let rimPx = CGPoint(x: center.x + radius, y: center.y)
            if let rv = basePixelToViewPoint(rimPx), hypot(vPt.x - rv.x, vPt.y - rv.y) <= hitRadius {
                return .loupeRadius
            }
            return nil

        default:
            guard let r = item.resizableRect else { return nil }
            let handles: [(CanvasResizeHandle, CGPoint)] = [
                (.topLeft, CGPoint(x: r.minX, y: r.minY)),
                (.top, CGPoint(x: r.midX, y: r.minY)),
                (.topRight, CGPoint(x: r.maxX, y: r.minY)),
                (.right, CGPoint(x: r.maxX, y: r.midY)),
                (.bottomRight, CGPoint(x: r.maxX, y: r.maxY)),
                (.bottom, CGPoint(x: r.midX, y: r.maxY)),
                (.bottomLeft, CGPoint(x: r.minX, y: r.maxY)),
                (.left, CGPoint(x: r.minX, y: r.midY))
            ]
            for (kind, px) in handles {
                if let hv = basePixelToViewPoint(px), hypot(vPt.x - hv.x, vPt.y - hv.y) <= hitRadius {
                    return .boxResize(kind, initialRect: r)
                }
            }
            return nil
        }
    }

    // MARK: - Element Hit-Testing & Hover Cursor

    private func elementHit(at viewPt: CGPoint) -> UUID? {
        guard let vm, let px = viewPointToBasePixel(viewPt) else { return nil }
        let disp = displayedImageRect()
        let compSize = vm.compositePixelSize
        guard disp.width > 1, compSize.width > 0 else { return nil }
        let ppp = disp.width / compSize.width
        guard ppp > 0.0001 else { return nil }
        let baseTol = 6.0 / ppp
        let extraPad = 4.0 / ppp
        return AnnotationHitTester.hitTest(
            items: vm.document.items,
            at: px,
            basePixelTolerance: baseTol,
            extraPixelPadding: extraPad
        )
    }

    private func cursor(for handleHit: HandleHit) -> NSCursor {
        switch handleHit {
        case .arrowMidpoint:
            return .pointingHand
        case .arrowStart, .arrowEnd, .lineStart, .lineEnd, .counterTail, .loupeRadius:
            return .crosshair
        case let .boxResize(handle, _):
            if #available(macOS 15.0, *) {
                switch handle {
                case .topLeft:
                    return NSCursor.frameResize(position: .topLeft, directions: .all)
                case .top:
                    return NSCursor.frameResize(position: .top, directions: .all)
                case .topRight:
                    return NSCursor.frameResize(position: .topRight, directions: .all)
                case .right:
                    return NSCursor.frameResize(position: .right, directions: .all)
                case .bottomRight:
                    return NSCursor.frameResize(position: .bottomRight, directions: .all)
                case .bottom:
                    return NSCursor.frameResize(position: .bottom, directions: .all)
                case .bottomLeft:
                    return NSCursor.frameResize(position: .bottomLeft, directions: .all)
                case .left:
                    return NSCursor.frameResize(position: .left, directions: .all)
                }
            } else {
                switch handle {
                case .top, .bottom:
                    return .resizeUpDown
                case .left, .right:
                    return .resizeLeftRight
                case .topLeft, .topRight, .bottomRight, .bottomLeft:
                    return .crosshair
                }
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let viewPt = convert(event.locationInWindow, from: nil)
        let axis = scrollAxis(at: viewPt)
        if axis != hoveredScrollAxis {
            hoveredScrollAxis = axis
            needsDisplay = true
        }
        updateCursor(at: viewPt)
    }

    override func cursorUpdate(with event: NSEvent) {
        let viewPt = convert(event.locationInWindow, from: nil)
        updateCursor(at: viewPt)
    }

    private func updateCursor(at viewPt: CGPoint) {
        if isDragPanning || isMovingExistingItem {
            NSCursor.closedHand.set()
            return
        }
        if scrollDrag != nil {
            NSCursor.arrow.set()
            return
        }
        if isSpaceHeld {
            NSCursor.openHand.set()
            return
        }
        if scrollAxis(at: viewPt) != nil {
            NSCursor.arrow.set()
            return
        }
        guard let vm else {
            NSCursor.arrow.set()
            return
        }
        if let selected = vm.selectedItem,
           let handleHit = hitTestHandle(atViewPoint: viewPt, for: selected) {
            cursor(for: handleHit).set()
            return
        }
        if vm.activeTool != .cropExpand, elementHit(at: viewPt) != nil {
            NSCursor.openHand.set()
            return
        }
        if vm.activeTool == .select && vm.isViewportScrollable {
            NSCursor.openHand.set()
            return
        }
        switch vm.activeTool {
        case .select:
            NSCursor.arrow.set()
        case .text:
            NSCursor.iBeam.set()
        default:
            NSCursor.crosshair.set()
        }
    }

    // MARK: - Mouse Events (Handle Drag, Double-Click Edit/Reset, & Drawing)

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let viewPt = convert(event.locationInWindow, from: nil)
        guard let vm else { return }

        // 0. Custom overlay scrollbar drag / track jump
        if let axis = scrollAxis(at: viewPt), let layout = scrollbarLayout(axis) {
            let pos = positionAlongTrack(viewPt, axis: axis, track: layout.track)
            let thumbStart: CGFloat = axis == .horizontal
                ? (layout.thumb.minX - layout.track.minX)
                : (layout.track.maxY - layout.thumb.maxY)
            let thumbLen: CGFloat = axis == .horizontal ? layout.thumb.width : layout.thumb.height
            if pos >= thumbStart && pos <= thumbStart + thumbLen {
                scrollDrag = (axis: axis, grab: pos - thumbStart)
            } else {
                scrollDrag = (axis: axis, grab: thumbLen * 0.5)
                applyScrollDrag(at: viewPt)
            }
            needsDisplay = true
            NSCursor.arrow.set()
            return
        }

        // 1. Space + drag panning
        if isSpaceHeld {
            isDragPanning = true
            lastPanViewPt = viewPt
            NSCursor.closedHand.set()
            return
        }

        guard let px = viewPointToBasePixel(viewPt) else { return }

        dragStartPx = px
        lastDragPx = px
        isMovingExistingItem = false
        activeDraftIndex = nil
        activeHandleDrag = nil

        // 2. Check white control handle hit on currently selected item FIRST (works in ANY tool mode!)
        if let selected = vm.selectedItem,
           let handleHit = hitTestHandle(atViewPoint: viewPt, for: selected),
           let idx = vm.selectedItemIndex {
            if event.clickCount == 2, case .arrowMidpoint = handleHit,
               case let .arrow(s, _, e, dbl, col, lw) = vm.document.items[idx].payload {
                // Double-click midpoint handle -> snap curved arrow back to straight!
                vm.pushUndoSnapshot()
                vm.document.items[idx].payload = .arrow(start: s, controlPoint: nil, end: e, isDoubleHeaded: dbl, color: col, lineWidth: lw)
                return
            }
            vm.pushUndoSnapshot()
            activeHandleDrag = handleHit
            return
        }

        // 3. Double-click any text item in any mode -> edit inline text!
        if event.clickCount == 2,
           let hitText = vm.document.items.reversed().first(where: {
               if case .text = $0.payload { return $0.boundingBox.insetBy(dx: -8, dy: -8).contains(px) }
               return false
           }),
           case let .text(origin, existingText, _, _, _, _) = hitText.payload {
            vm.selectedItemID = hitText.id
            onRequestEditExistingText?(hitText.id, origin, existingText)
            return
        }

        // 4. Any tool except Crop: hitting an existing element selects & starts moving it
        if vm.activeTool != .cropExpand, let hitID = elementHit(at: viewPt) {
            vm.selectedItemID = hitID
            vm.pushUndoSnapshot()
            isMovingExistingItem = true
            NSCursor.closedHand.set()
            return
        }

        // 5. Select mode on empty space -> deselect & start hand-pan if image overflows viewport
        if vm.activeTool == .select {
            vm.selectedItemID = nil
            if vm.isViewportScrollable {
                isDragPanning = true
                lastPanViewPt = viewPt
                NSCursor.closedHand.set()
            }
            return
        }

        if vm.activeTool == .text {
            onRequestNewTextAtPixelPoint?(px)
            return
        }

        if vm.activeTool == .loupe {
            vm.pushUndoSnapshot()
            let item = AnnotationItem(
                payload: .loupe(center: px, radius: 95, magnification: vm.loupeMagnification, borderColor: vm.strokeColor),
                hasShadow: vm.drawObjectShadow
            )
            vm.document.items.append(item)
            vm.selectedItemID = item.id
            return
        }

        if vm.activeTool == .stepCounter {
            vm.pushUndoSnapshot()
            let num = vm.nextAvailableStepNumber(useLetters: vm.useLetterSteps)
            let item = AnnotationItem(
                payload: .stepCounter(center: px, tailTarget: nil, number: num, useLetters: vm.useLetterSteps, color: vm.strokeColor, radius: vm.stepCounterRadius),
                hasShadow: vm.drawObjectShadow
            )
            vm.document.items.append(item)
            activeDraftIndex = vm.document.items.count - 1
            vm.selectedItemID = item.id
            return
        }

        if vm.activeTool == .cropExpand {
            return
        }

        // 4. Begin interactive vector / redaction creation
        vm.pushUndoSnapshot()
        let lw = vm.strokeWidth * 2.0
        let initialItem: AnnotationItem
        switch vm.activeTool {
        case .arrow, .curvedArrow, .doubleArrow:
            let dbl = (vm.activeTool == .doubleArrow) || vm.arrowPresetDoubleHeaded
            initialItem = AnnotationItem(
                payload: .arrow(start: px, controlPoint: nil, end: px, isDoubleHeaded: dbl, color: vm.strokeColor, lineWidth: lw),
                arrowBodyStyle: vm.arrowBodyStyle,
                dashPattern: vm.dashPattern,
                hasShadow: vm.drawObjectShadow
            )
        case .rectangle:
            initialItem = AnnotationItem(
                payload: .shape(kind: .rectangle, start: px, end: px, cornerRadius: vm.shapeCornerRadius, color: vm.strokeColor, lineWidth: lw),
                dashPattern: vm.dashPattern,
                shapeFillMode: vm.shapeFillMode,
                hasShadow: vm.drawObjectShadow
            )
        case .filledRectangle:
            let mode: ShapeFillMode = (vm.shapeFillMode == .outline) ? .highlightTint : vm.shapeFillMode
            initialItem = AnnotationItem(
                payload: .shape(kind: .rectangle, start: px, end: px, cornerRadius: vm.shapeCornerRadius, color: vm.strokeColor, lineWidth: lw),
                dashPattern: vm.dashPattern,
                shapeFillMode: mode,
                hasShadow: vm.drawObjectShadow
            )
        case .ellipse:
            initialItem = AnnotationItem(
                payload: .shape(kind: .ellipse, start: px, end: px, cornerRadius: 0, color: vm.strokeColor, lineWidth: lw),
                dashPattern: vm.dashPattern,
                shapeFillMode: vm.shapeFillMode,
                hasShadow: vm.drawObjectShadow
            )
        case .line:
            initialItem = AnnotationItem(
                payload: .shape(kind: .line, start: px, end: px, cornerRadius: 0, color: vm.strokeColor, lineWidth: lw),
                dashPattern: vm.dashPattern,
                hasShadow: vm.drawObjectShadow
            )
        case .pen, .highlighter:
            initialItem = AnnotationItem(
                payload: .freehand(points: [px], isHighlighter: vm.activeTool == .highlighter, color: vm.strokeColor, lineWidth: lw),
                dashPattern: vm.dashPattern,
                hasShadow: vm.drawObjectShadow
            )
        case .redactBlur, .redactPixelate, .redactSolid:
            let chosenStyle: RedactStyle
            if vm.activeTool == .redactSolid {
                chosenStyle = .solid
            } else if vm.activeTool == .redactBlur && (vm.redactStyle == .pixelate || vm.redactStyle == .securePixelate) {
                chosenStyle = .secureBlur
            } else {
                chosenStyle = vm.redactStyle
            }
            initialItem = AnnotationItem(
                payload: .redact(rect: CGRect(origin: px, size: .zero), style: chosenStyle, intensity: vm.redactIntensity, solidColor: vm.strokeColor)
            )
        case .spotlight:
            initialItem = AnnotationItem(
                payload: .spotlight(rect: CGRect(origin: px, size: .zero), isEllipse: vm.spotlightIsEllipse, cornerRadius: 14),
                spotlightDimOpacity: vm.spotlightDimOpacity
            )
        default:
            return
        }
        vm.document.items.append(initialItem)
        activeDraftIndex = vm.document.items.count - 1
        vm.selectedItemID = initialItem.id
    }

    override func mouseDragged(with event: NSEvent) {
        let viewPt = convert(event.locationInWindow, from: nil)
        if scrollDrag != nil {
            applyScrollDrag(at: viewPt)
            return
        }
        if isDragPanning {
            if let vm, let last = lastPanViewPt {
                let dx = viewPt.x - last.x
                let dy = viewPt.y - last.y
                vm.pan(by: CGSize(width: -dx, height: dy))
                lastPanViewPt = viewPt
                needsDisplay = true
            }
            NSCursor.closedHand.set()
            return
        }

        guard let vm, let start = dragStartPx, let current = viewPointToBasePixel(viewPt) else { return }
        let shiftHeld = event.modifierFlags.contains(.shift)

        // 1. Handle active white control handle deformation!
        if let handleHit = activeHandleDrag, let idx = vm.selectedItemIndex {
            switch handleHit {
            case .arrowStart:
                if case let .arrow(_, cp, e, dbl, col, lw) = vm.document.items[idx].payload {
                    vm.document.items[idx].payload = .arrow(start: current, controlPoint: cp, end: e, isDoubleHeaded: dbl, color: col, lineWidth: lw)
                }
            case .arrowEnd:
                if case let .arrow(s, cp, _, dbl, col, lw) = vm.document.items[idx].payload {
                    vm.document.items[idx].payload = .arrow(start: s, controlPoint: cp, end: current, isDoubleHeaded: dbl, color: col, lineWidth: lw)
                }
            case .arrowMidpoint:
                if case let .arrow(s, _, e, dbl, col, lw) = vm.document.items[idx].payload {
                    let cp = AnnotationItem.controlPointForMidpoint(current, start: s, end: e)
                    vm.document.items[idx].payload = .arrow(start: s, controlPoint: cp, end: e, isDoubleHeaded: dbl, color: col, lineWidth: lw)
                }
            case .lineStart:
                if case let .shape(kind, _, e, cr, col, lw) = vm.document.items[idx].payload {
                    vm.document.items[idx].payload = .shape(kind: kind, start: current, end: e, cornerRadius: cr, color: col, lineWidth: lw)
                }
            case .lineEnd:
                if case let .shape(kind, s, _, cr, col, lw) = vm.document.items[idx].payload {
                    vm.document.items[idx].payload = .shape(kind: kind, start: s, end: current, cornerRadius: cr, color: col, lineWidth: lw)
                }
            case let .boxResize(handle, initialRect):
                let nextRect = AnnotationItem.applyHandleDrag(
                    initialRect: initialRect,
                    handle: handle,
                    currentPoint: current,
                    lockSquareAspect: shiftHeld
                )
                vm.document.items[idx].setResizableRect(nextRect)
            case .counterTail:
                if case let .stepCounter(center, _, num, letters, col, r) = vm.document.items[idx].payload {
                    let dist = hypot(current.x - center.x, current.y - center.y)
                    vm.document.items[idx].payload = .stepCounter(center: center, tailTarget: dist > r + 4 ? current : nil, number: num, useLetters: letters, color: col, radius: r)
                }
            case .loupeRadius:
                if case let .loupe(center, _, mag, bc) = vm.document.items[idx].payload {
                    let newR = min(max(hypot(current.x - center.x, current.y - center.y), 28), 320)
                    vm.document.items[idx].payload = .loupe(center: center, radius: newR, magnification: mag, borderColor: bc)
                }
            }
            lastDragPx = current
            return
        }

        // 2. Move selected item
        if isMovingExistingItem, let idx = vm.selectedItemIndex, let last = lastDragPx {
            let delta = CGSize(width: current.x - last.x, height: current.y - last.y)
            vm.document.items[idx].translate(by: delta)
            lastDragPx = current
            NSCursor.closedHand.set()
            return
        }

        // 3. Live draft item creation
        guard let idx = activeDraftIndex, idx < vm.document.items.count else { return }
        let lw = vm.strokeWidth * 2.0

        var targetEnd = current
        if shiftHeld {
            let dx = current.x - start.x
            let dy = current.y - start.y
            let side = max(abs(dx), abs(dy))
            targetEnd = CGPoint(x: start.x + (dx >= 0 ? side : -side), y: start.y + (dy >= 0 ? side : -side))
        }
        let box = CGRect(
            x: min(start.x, targetEnd.x),
            y: min(start.y, targetEnd.y),
            width: abs(targetEnd.x - start.x),
            height: abs(targetEnd.y - start.y)
        )

        switch vm.activeTool {
        case .arrow, .doubleArrow, .curvedArrow:
            let dbl = (vm.activeTool == .doubleArrow) || vm.arrowPresetDoubleHeaded
            let isCurved = (vm.activeTool == .curvedArrow) || vm.arrowPresetCurved
            let cp: CGPoint?
            if isCurved {
                let mid = CGPoint(x: (start.x + current.x) * 0.5, y: (start.y + current.y) * 0.5)
                let dx = current.x - start.x
                let dy = current.y - start.y
                cp = CGPoint(x: mid.x - dy * 0.25, y: mid.y + dx * 0.25)
            } else {
                cp = nil
            }
            vm.document.items[idx].payload = .arrow(start: start, controlPoint: cp, end: current, isDoubleHeaded: dbl, color: vm.strokeColor, lineWidth: lw)

        case .rectangle, .filledRectangle:
            vm.document.items[idx].payload = .shape(kind: .rectangle, start: start, end: targetEnd, cornerRadius: vm.shapeCornerRadius, color: vm.strokeColor, lineWidth: lw)

        case .ellipse:
            vm.document.items[idx].payload = .shape(kind: .ellipse, start: start, end: targetEnd, cornerRadius: 0, color: vm.strokeColor, lineWidth: lw)

        case .line:
            vm.document.items[idx].payload = .shape(kind: .line, start: start, end: current, cornerRadius: 0, color: vm.strokeColor, lineWidth: lw)

        case .pen, .highlighter:
            if case let .freehand(oldPts, hi, col, w) = vm.document.items[idx].payload {
                var pts = oldPts
                pts.append(current)
                vm.document.items[idx].payload = .freehand(points: pts, isHighlighter: hi, color: col, lineWidth: w)
            }

        case .stepCounter:
            if case let .stepCounter(center, _, num, letters, col, r) = vm.document.items[idx].payload {
                let dist = hypot(current.x - center.x, current.y - center.y)
                vm.document.items[idx].payload = .stepCounter(center: center, tailTarget: dist > r + 8 ? current : nil, number: num, useLetters: letters, color: col, radius: r)
            }

        case .redactBlur, .redactPixelate, .redactSolid:
            if case let .redact(_, st, inten, sc) = vm.document.items[idx].payload {
                vm.document.items[idx].payload = .redact(rect: box, style: st, intensity: inten, solidColor: sc)
            }

        case .spotlight:
            vm.document.items[idx].payload = .spotlight(rect: box, isEllipse: vm.spotlightIsEllipse, cornerRadius: 14)

        default:
            break
        }
        lastDragPx = current
    }

    override func mouseUp(with event: NSEvent) {
        let viewPt = convert(event.locationInWindow, from: nil)
        if scrollDrag != nil {
            scrollDrag = nil
            hoveredScrollAxis = scrollAxis(at: viewPt)
            needsDisplay = true
            updateCursor(at: viewPt)
            return
        }
        if isDragPanning {
            isDragPanning = false
            lastPanViewPt = nil
            updateCursor(at: viewPt)
            return
        }
        if let vm, vm.activeTool == .cropExpand,
           let start = dragStartPx,
           let end = viewPointToBasePixel(viewPt) {
            let box = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
            if box.width >= 16 && box.height >= 16 {
                vm.pushUndoSnapshot()
                vm.document.cropRect = box
                vm.activeTool = .select
            }
        }
        activeDraftIndex = nil
        isMovingExistingItem = false
        activeHandleDrag = nil
        updateCursor(at: viewPt)
    }

    // MARK: - Single-Key & Modifier Keyboard Shortcuts (ADR-17)

    override func keyDown(with event: NSEvent) {
        guard let vm else { super.keyDown(with: event); return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCmd = flags.contains(.command)
        let hasShift = flags.contains(.shift)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // 1. Command shortcuts
        if hasCmd {
            switch chars {
            case "z":
                if hasShift { vm.redo() } else { vm.undo() }
                return
            case "d":
                vm.duplicateSelectedItem()
                return
            case "c":
                if hasShift {
                    vm.copyToClipboardAndClose()
                } else {
                    vm.copyToClipboardNow()
                }
                return
            case "s":
                vm.exportToDisk()
                return
            default:
                super.keyDown(with: event)
                return
            }
        }

        // 2. Delete / Escape / Arrow Nudge (1px or 10px)
        switch Int(event.keyCode) {
        case kVK_Delete, kVK_ForwardDelete:
            vm.deleteSelectedItem()
            return
        case kVK_Escape:
            if vm.selectedItemID != nil {
                vm.selectedItemID = nil
            } else if vm.showBackgroundDrawer {
                vm.showBackgroundDrawer = false
            }
            return
        case kVK_LeftArrow:
            nudgeSelectedItem(dx: hasShift ? -10 : -1, dy: 0)
            return
        case kVK_RightArrow:
            nudgeSelectedItem(dx: hasShift ? 10 : 1, dy: 0)
            return
        case kVK_UpArrow:
            nudgeSelectedItem(dx: 0, dy: hasShift ? -10 : -1)
            return
        case kVK_DownArrow:
            nudgeSelectedItem(dx: 0, dy: hasShift ? 10 : 1)
            return
        case kVK_Space:
            if !isSpaceHeld {
                isSpaceHeld = true
                if !isDragPanning {
                    NSCursor.openHand.set()
                }
            }
            return
        default:
            break
        }

        // 3. Single-key tool & size hotkeys
        switch chars {
        case "v":
            vm.activeTool = .select
        case "a":
            vm.selectedItemID = nil
            vm.activeTool = .arrow
        case "r":
            vm.selectedItemID = nil
            vm.activeTool = .rectangle
            vm.shapeFillMode = .outline
        case "f":
            vm.selectedItemID = nil
            vm.activeTool = .filledRectangle
            if vm.shapeFillMode == .outline { vm.shapeFillMode = .highlightTint }
        case "e":
            vm.selectedItemID = nil
            vm.activeTool = .ellipse
        case "l":
            vm.selectedItemID = nil
            vm.activeTool = .line
        case "t":
            vm.selectedItemID = nil
            vm.activeTool = .text
        case "p":
            vm.selectedItemID = nil
            vm.activeTool = .redactPixelate
        case "h":
            vm.selectedItemID = nil
            vm.activeTool = .spotlight
        case "c":
            vm.selectedItemID = nil
            vm.activeTool = .stepCounter
        case "d":
            vm.selectedItemID = nil
            vm.activeTool = .pen
        case "m":
            vm.selectedItemID = nil
            vm.activeTool = .highlighter
        case "b":
            vm.showBackgroundDrawer.toggle()
        case "k":
            vm.selectedItemID = nil
            vm.activeTool = .cropExpand
        case "`", "~", "-", "_", "[":
            vm.adjustActiveSize(delta: -1)
        case "+", "=", "]":
            vm.adjustActiveSize(delta: +1)
        default:
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if Int(event.keyCode) == kVK_Space {
            isSpaceHeld = false
            isDragPanning = false
            lastPanViewPt = nil
            if let win = window {
                let viewPt = convert(win.mouseLocationOutsideOfEventStream, from: nil)
                updateCursor(at: viewPt)
            }
            return
        }
        super.keyUp(with: event)
    }

    private func nudgeSelectedItem(dx: CGFloat, dy: CGFloat) {
        guard let vm, let idx = vm.selectedItemIndex else { return }
        vm.pushUndoSnapshot()
        vm.document.items[idx].translate(by: CGSize(width: dx, height: dy))
    }
}

// MARK: - Split Copy Toolbar Button (`[复制 | ▾]` -> Dropdown `复制到粘贴板` Copies & Closes Editor)

private struct CopySplitToolbarButton: View {
    let copyTitle: String
    let copyAndCloseTitle: String
    let onCopyOnly: () -> Void
    let onCopyAndClose: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onCopyOnly) {
                HStack(spacing: 5) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11.5, weight: .medium))
                    Text(copyTitle)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                }
                .padding(.leading, 9)
                .padding(.trailing, 7)
                .frame(height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .lshotTooltip(copyTitle, shortcut: "⌘C")

            Rectangle()
                .fill(Color.primary.opacity(0.16))
                .frame(width: 1, height: 15)

            CopyDropdownChevronRepresentable(
                menuItemTitle: copyAndCloseTitle,
                onSelectCopyAndClose: onCopyAndClose
            )
            .frame(width: 21, height: 24)
            .lshotTooltip(copyAndCloseTitle, shortcut: "⌘⇧C")
        }
        .background(
            Color.primary.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.8)
        )
    }
}

private struct CopyDropdownChevronRepresentable: NSViewRepresentable {
    let menuItemTitle: String
    let onSelectCopyAndClose: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(menuItemTitle: menuItemTitle, onSelectCopyAndClose: onSelectCopyAndClose)
    }

    func makeNSView(context: Context) -> NSButton {
        let btn = NSButton(frame: CGRect(x: 0, y: 0, width: 21, height: 24))
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        let cfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)
        btn.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: menuItemTitle)?
            .withSymbolConfiguration(cfg)
        btn.imagePosition = .imageOnly
        btn.contentTintColor = .labelColor
        btn.target = context.coordinator
        btn.action = #selector(Coordinator.openMenu(_:))
        return btn
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.menuItemTitle = menuItemTitle
        context.coordinator.onSelectCopyAndClose = onSelectCopyAndClose
    }

    final class Coordinator: NSObject {
        var menuItemTitle: String
        var onSelectCopyAndClose: () -> Void

        init(menuItemTitle: String, onSelectCopyAndClose: @escaping () -> Void) {
            self.menuItemTitle = menuItemTitle
            self.onSelectCopyAndClose = onSelectCopyAndClose
        }

        @MainActor
        @objc func openMenu(_ sender: NSButton) {
            TooltipCenter.shared.dismissForInteraction()
            let menu = NSMenu()
            let item = NSMenuItem(
                title: menuItemTitle,
                action: #selector(triggerCopyAndClose),
                keyEquivalent: "c"
            )
            item.keyEquivalentModifierMask = [.command, .shift]
            item.target = self
            item.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
            menu.addItem(item)
            menu.popUp(
                positioning: nil,
                at: CGPoint(x: -4, y: sender.bounds.height + 4),
                in: sender
            )
        }

        @MainActor
        @objc private func triggerCopyAndClose() {
            onSelectCopyAndClose()
        }
    }
}
