import Foundation
import AppKit
import UniformTypeIdentifiers
import LShotCore
import LShotGraphics
import LShotAutomation
import LShotCapture
import LShotOverlay
import LShotAnnotate
import LShotScrolling
import LShotIntelligence
import LShotRecording
import LShotStudio

/// Central application orchestrator wiring all 8 LShot subsystems,
/// global shortcuts, `lshot://` URL scheme routing, and zero-clutter post-capture workflows.
@MainActor
public final class AppCoordinator {
    public static let shared = AppCoordinator()

    public init() {
        wireCallbacks()
    }

    private func wireCallbacks() {
        // 1. Global Shortcuts & Conflict Settings Jump
        GlobalHotkeyManager.shared.onActionTriggered = { [weak self] action in
            self?.performShortcutAction(action)
        }
        GlobalHotkeyManager.shared.onOpenShortcutSettingsRequested = {
            SettingsWindowManager.shared.showSettings(tab: .shortcuts)
        }

        // 2. Quick Access Overlay & Annotate Window Callbacks
        let qa = QuickAccessOverlayController.shared
        qa.onOpenAnnotate = { record in
            AnnotateWindowManager.shared.openEditor(for: record)
        }
        qa.onOpenStudio = { record in
            StudioWindowManager.shared.openStudio(for: record)
        }
        qa.onPinRecord = { [weak self] record in
            self?.pinHistoryRecord(record)
        }
        qa.onRenderCompositeImage = { record in
            let doc = BundleStore.shared.loadAnnotations(in: record.bundleURL)
            return AnnotationRenderer.render(
                record: record,
                document: doc,
                addHairlineBorder: AppSettings.shared.add1pxScreenshotBorder
            )
        }
        qa.onRunOCR = { record in
            if let cg = AnnotationRenderer.render(record: record, document: BundleStore.shared.loadAnnotations(in: record.bundleURL)) {
                OCRCapsuleHUDController.shared.processImageAndPresent(
                    cg,
                    cocoaRect: nil,
                    backingScale: CGFloat(record.manifest.backingScaleFactor)
                )
            }
        }
        OCRCapsuleHUDController.shared.onOpenSettings = {
            SettingsWindowManager.shared.showSettings(tab: .translate)
        }
        qa.onTranslate = { record in
            if let cg = AnnotationRenderer.render(record: record, document: BundleStore.shared.loadAnnotations(in: record.bundleURL)) {
                TranslationOverlayController.shared.present(
                    image: cg,
                    cocoaRect: nil,
                    backingScale: CGFloat(record.manifest.backingScaleFactor)
                )
            }
        }
        qa.onSaveRecord = { [weak self] record in
            self?.saveRecordInteractive(record)
        }
        TranslationOverlayController.shared.onPin = { img, rect in
            let screen = NSScreen.screens.first(where: { $0.frame.intersects(rect) }) ?? NSScreen.main
            let scale = Double(screen?.backingScaleFactor ?? 2.0)
            PinWindowManager.shared.pinImage(img, backingScale: scale, origin: rect.origin)
        }
        TranslationOverlayController.shared.onOpenSettings = {
            SettingsWindowManager.shared.showSettings(tab: .translate)
        }
        AnnotateWindowManager.shared.onPinRecord = { [weak self] record in
            self?.pinHistoryRecord(record)
        }

        // 3. History Browser Callbacks
        CaptureHistoryWindowManager.shared.onOpenStudioRecord = { record in
            StudioWindowManager.shared.openStudio(for: record)
        }
        CaptureHistoryWindowManager.shared.onPinRecord = { [weak self] record in
            self?.pinHistoryRecord(record)
        }

        // 4. Multi-Track Screen Recorder Completion
        MultiTrackScreenRecorder.shared.onRecordingFinished = { [weak self] record in
            DesktopClutterHider.shared.endCaptureSessionScope()
            self?.autoSaveToConfiguredFolderIfEnabled(record)
            QuickAccessOverlayController.shared.present(record: record)
        }
    }

    // MARK: - Dispatch Global Actions

    public func performShortcutAction(_ action: ShortcutAction) {
        switch action {
        case .allInOne:
            startInteractiveCapture(
                mode: .area,
                showToolbar: AppSettings.shared.showAllInOneBottomBar,
                keepSelectionResident: true
            )
        case .captureArea:
            startInteractiveCapture(mode: .area, showToolbar: false)
        case .captureWindow:
            startInteractiveCapture(mode: .window, showToolbar: false)
        case .captureFullscreen:
            captureInstantFullscreen()
        case .capturePreviousArea:
            capturePreviousArea()
        case .scrollingCapture:
            startInteractiveCapture(mode: .scrolling, showToolbar: false)
        case .selfTimer:
            let delay = AppSettings.shared.selfTimerSeconds
            InteractiveCaptureSession.shared.beginSelfTimerCapture(seconds: delay) { [weak self] in
                self?.captureInstantFullscreen()
            }
        case .captureTextOCR:
            startInteractiveCapture(mode: .ocr, showToolbar: false)
        case .captureTranslate:
            startInteractiveCapture(mode: .translate, showToolbar: false)
        case .recordScreen:
            startInteractiveCapture(mode: .record, showToolbar: false)
        case .recordGIF:
            startInteractiveCapture(mode: .record, showToolbar: false, preferGIFRecording: true)
        case .pinFromClipboard:
            _ = PinWindowManager.shared.pinFromClipboard()
        case .annotateFromClipboard:
            annotateFromClipboard()
        case .openHistory:
            CaptureHistoryWindowManager.shared.showHistoryWindow()
        case .toggleDesktopIcons:
            DesktopClutterHider.shared.togglePersistentHide()
        case .restoreRecentlyClosed:
            if let restored = HistoryManager.shared.popRecentlyClosed() {
                QuickAccessOverlayController.shared.present(record: restored)
            }
        }
    }

    // MARK: - URL Scheme & CLI Command Execution (`lshot://`)

    public func handleURL(_ url: URL) {
        guard let cmd = URLSchemeRouter.parse(url) else { return }
        executeAutomationCommand(cmd)
    }

    public func executeAutomationCommand(_ cmd: AutomationCommand) {
        if let delay = cmd.delaySeconds, delay > 0 {
            var delayedCmd = cmd
            delayedCmd.delaySeconds = nil
            InteractiveCaptureSession.shared.beginSelfTimerCapture(seconds: delay) { [weak self] in
                self?.executeAutomationCommand(delayedCmd)
            }
            return
        }

        switch cmd.route {
        case .allInOne:
            startInteractiveCapture(
                mode: .area,
                showToolbar: AppSettings.shared.showAllInOneBottomBar,
                keepSelectionResident: true,
                postAction: cmd.postAction
            )
        case .captureArea:
            if let rect = cmd.explicitRect {
                Task { @MainActor in
                    DesktopClutterHider.shared.beginCaptureSessionScope()
                    defer { DesktopClutterHider.shared.endCaptureSessionScope() }
                    if let (img, scale) = try? await ScreenSnapshotService.shared.captureRegion(cocoaRect: rect) {
                        SoundEffectsPlayer.play(.shutter)
                        finalizeImageCapture(kind: .area, composite: img, isolated: nil, scale: scale, postAction: cmd.postAction)
                    }
                }
            } else {
                startInteractiveCapture(mode: .area, showToolbar: false, postAction: cmd.postAction)
            }
        case .capturePreviousArea:
            capturePreviousArea(postAction: cmd.postAction)
        case .captureWindow:
            startInteractiveCapture(mode: .window, showToolbar: false, postAction: cmd.postAction)
        case .captureFullscreen:
            captureInstantFullscreen(displayIndex: cmd.displayIndex, postAction: cmd.postAction)
        case .selfTimer:
            let secs = AppSettings.shared.selfTimerSeconds
            InteractiveCaptureSession.shared.beginSelfTimerCapture(seconds: secs) { [weak self] in
                self?.captureInstantFullscreen(displayIndex: cmd.displayIndex, postAction: cmd.postAction)
            }
        case .scrollingCapture:
            startInteractiveCapture(mode: .scrolling, showToolbar: false, postAction: cmd.postAction)
        case .recordScreen:
            startInteractiveCapture(mode: .record, showToolbar: false)
        case .recordGIF:
            startInteractiveCapture(mode: .record, showToolbar: false, preferGIFRecording: true)
        case .captureText:
            if let fp = cmd.filepath, let img = BundleStore.shared.loadCGImage(at: URL(fileURLWithPath: fp)) {
                let scale = NSScreen.main?.backingScaleFactor ?? 2.0
                OCRCapsuleHUDController.shared.processImageAndPresent(
                    img,
                    cocoaRect: nil,
                    backingScale: scale,
                    forcedKeepLineBreaks: cmd.keepLineBreaks
                )
            } else {
                startInteractiveCapture(mode: .ocr, showToolbar: false, forcedOCRLineBreaks: cmd.keepLineBreaks)
            }
        case .captureTranslate:
            if let fp = cmd.filepath, let img = BundleStore.shared.loadCGImage(at: URL(fileURLWithPath: fp)) {
                let scale = NSScreen.main?.backingScaleFactor ?? 2.0
                TranslationOverlayController.shared.present(image: img, cocoaRect: nil, backingScale: scale)
            } else {
                startInteractiveCapture(mode: .translate, showToolbar: false)
            }
        case .pin:
            if let fp = cmd.filepath, let img = BundleStore.shared.loadCGImage(at: URL(fileURLWithPath: fp)) {
                PinWindowManager.shared.pinImage(img, backingScale: Double(NSScreen.main?.backingScaleFactor ?? 2.0))
            } else {
                _ = PinWindowManager.shared.pinFromClipboard()
            }
        case .openAnnotate:
            if let fp = cmd.filepath {
                openExternalFile(URL(fileURLWithPath: fp))
            } else {
                annotateFromClipboard()
            }
        case .openStudio:
            if let fp = cmd.filepath {
                openExternalFile(URL(fileURLWithPath: fp))
            } else if let latestVid = HistoryManager.shared.records.first(where: { $0.manifest.kind.isVideoOrGIF }) {
                StudioWindowManager.shared.openStudio(for: latestVid)
            }
        case .openHistory:
            CaptureHistoryWindowManager.shared.showHistoryWindow()
        case .toggleDesktopIcons:
            DesktopClutterHider.shared.togglePersistentHide()
        case .hideDesktopIcons:
            AppSettings.shared.desktopHideMode = .persistent
            DesktopClutterHider.shared.setHidden(true)
        case .showDesktopIcons:
            AppSettings.shared.desktopHideMode = .off
            DesktopClutterHider.shared.setHidden(false)
        case .restoreRecentlyClosed:
            if let restored = HistoryManager.shared.popRecentlyClosed() {
                QuickAccessOverlayController.shared.present(record: restored)
            }
        case .openSettings:
            SettingsWindowManager.shared.showSettings()
        }
    }

    // MARK: - Capture Orchestration

    public func startInteractiveCapture(
        mode: InteractiveCaptureMode,
        showToolbar: Bool,
        keepSelectionResident: Bool? = nil,
        postAction: AutomationCommand.PostAction = .default,
        preferGIFRecording: Bool = false,
        forcedOCRLineBreaks: Bool? = nil
    ) {
        if !PermissionCoordinator.shared.hasScreenRecording {
            _ = PermissionCoordinator.shared.requestScreenRecording()
            SettingsWindowManager.shared.showSettings(tab: .permissions)
            return
        }

        DesktopClutterHider.shared.beginCaptureSessionScope()

        InteractiveCaptureSession.shared.beginSession(
            initialMode: mode,
            showToolbar: showToolbar,
            keepSelectionResident: keepSelectionResident
        ) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .cancelled:
                DesktopClutterHider.shared.endCaptureSessionScope()

            case let .capturedArea(image, _, scale, intent):
                DesktopClutterHider.shared.endCaptureSessionScope()
                let effectivePostAction: AutomationCommand.PostAction
                switch intent {
                case .standard: effectivePostAction = postAction
                case .annotate: effectivePostAction = .annotate
                case .pin: effectivePostAction = .pin
                }
                self.finalizeImageCapture(kind: .area, composite: image, isolated: nil, scale: scale, postAction: effectivePostAction)

            case let .capturedFullscreen(image, scale):
                DesktopClutterHider.shared.endCaptureSessionScope()
                self.finalizeImageCapture(kind: .fullscreen, composite: image, isolated: nil, scale: scale, postAction: postAction)

            case let .capturedWindow(winRes):
                DesktopClutterHider.shared.endCaptureSessionScope()
                self.finalizeImageCapture(
                    kind: .window,
                    composite: winRes.compositeDesktopImage,
                    isolated: winRes.isolatedTransparentWindowImage,
                    scale: winRes.backingScale,
                    appName: winRes.appName,
                    bundleID: winRes.bundleID,
                    windowTitle: winRes.windowTitle,
                    omitShadow: winRes.omitShadow,
                    postAction: postAction
                )

            case let .startScrollingCapture(cocoaRect, backingScale):
                ScrollingCaptureSession.shared.startSession(cocoaRect: cocoaRect, backingScale: backingScale) { [weak self] rec in
                    DesktopClutterHider.shared.endCaptureSessionScope()
                    self?.autoSaveToConfiguredFolderIfEnabled(rec)
                    self?.dispatchPostAction(postAction, for: rec)
                }

            case let .startScreenRecording(cocoaRect, windowID, preferGIF):
                let spec: RecordingTargetSpec
                if let windowID {
                    spec = .window(windowID: windowID)
                } else if let cocoaRect {
                    spec = .area(cocoaRect: cocoaRect)
                } else {
                    spec = .fullscreen(displayID: nil)
                }
                RecordingHUDCoordinator.shared.presentSetupHUD(target: spec, preferGIF: preferGIF || preferGIFRecording)

            case let .performOCR(image, cocoaRect, scale):
                DesktopClutterHider.shared.endCaptureSessionScope()
                OCRCapsuleHUDController.shared.processImageAndPresent(
                    image,
                    cocoaRect: cocoaRect,
                    backingScale: CGFloat(scale),
                    forcedKeepLineBreaks: forcedOCRLineBreaks
                )

            case let .performTranslate(image, cocoaRect, scale):
                DesktopClutterHider.shared.endCaptureSessionScope()
                TranslationOverlayController.shared.present(
                    image: image,
                    cocoaRect: cocoaRect,
                    backingScale: CGFloat(scale)
                )
            }
        }
    }

    public func captureInstantFullscreen(
        displayIndex: Int? = nil,
        postAction: AutomationCommand.PostAction = .default
    ) {
        guard PermissionCoordinator.shared.hasScreenRecording else {
            _ = PermissionCoordinator.shared.requestScreenRecording()
            SettingsWindowManager.shared.showSettings(tab: .permissions)
            return
        }
        Task { @MainActor in
            DesktopClutterHider.shared.beginCaptureSessionScope()
            defer { DesktopClutterHider.shared.endCaptureSessionScope() }
            guard let snaps = try? await ScreenSnapshotService.shared.captureAllDisplaySnapshots(
                includeCursor: AppSettings.shared.includeCursorInScreenshots
            ), !snaps.isEmpty else { return }

            let chosen: DisplaySnapshot
            if let idx = displayIndex, idx >= 1 && idx <= snaps.count {
                chosen = snaps[idx - 1]
            } else {
                let mouse = NSEvent.mouseLocation
                chosen = snaps.first(where: { $0.cocoaFrame.contains(mouse) }) ?? snaps[0]
            }
            SoundEffectsPlayer.play(.shutter)
            finalizeImageCapture(kind: .fullscreen, composite: chosen.image, isolated: nil, scale: chosen.backingScale, postAction: postAction)
        }
    }

    public func capturePreviousArea(postAction: AutomationCommand.PostAction = .default) {
        guard let prevRect = AppSettings.shared.lastCaptureRect else {
            startInteractiveCapture(mode: .area, showToolbar: false, postAction: postAction)
            return
        }
        Task { @MainActor in
            DesktopClutterHider.shared.beginCaptureSessionScope()
            defer { DesktopClutterHider.shared.endCaptureSessionScope() }
            if let (img, scale) = try? await ScreenSnapshotService.shared.captureRegion(
                cocoaRect: prevRect,
                includeCursor: AppSettings.shared.includeCursorInScreenshots
            ) {
                SoundEffectsPlayer.play(.shutter)
                finalizeImageCapture(kind: .area, composite: img, isolated: nil, scale: scale, postAction: postAction)
            }
        }
    }

    public func annotateFromClipboard() {
        let pb = NSPasteboard.general
        guard let data = pb.data(forType: .png) ?? pb.data(forType: .tiff),
              let nsImg = NSImage(data: data),
              let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let scale = Double(NSScreen.main?.backingScaleFactor ?? 2.0)
        finalizeImageCapture(kind: .area, composite: cg, isolated: nil, scale: scale, postAction: .annotate)
    }

    public func openFileDialog() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true // .lshot / .lshotrec are package directories
        panel.canChooseFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            openExternalFile(url)
        }
    }

    public func openExternalFile(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if ext == "lshot" || ext == "lshotrec" {
            if let imported = try? BundleStore.shared.importProjectBundle(from: url) {
                HistoryManager.shared.registerRecord(imported)
                if imported.manifest.kind.isVideoOrGIF {
                    StudioWindowManager.shared.openStudio(for: imported)
                } else {
                    AnnotateWindowManager.shared.openEditor(for: imported)
                }
            }
            return
        }
        if let cg = BundleStore.shared.loadCGImage(at: url) {
            finalizeImageCapture(
                kind: .area,
                composite: cg,
                isolated: nil,
                scale: 2.0,
                appName: url.deletingPathExtension().lastPathComponent,
                postAction: .annotate
            )
        }
    }

    // MARK: - Finalize & Post-Capture Routing

    private func finalizeImageCapture(
        kind: CaptureKind,
        composite: CGImage,
        isolated: CGImage?,
        scale: Double,
        appName: String? = nil,
        bundleID: String? = nil,
        windowTitle: String? = nil,
        omitShadow: Bool = false,
        postAction: AutomationCommand.PostAction
    ) {
        let primaryImg = isolated ?? composite
        let manifest = CaptureManifest(
            kind: kind,
            sourceAppName: appName,
            sourceBundleID: bundleID,
            windowTitle: windowTitle,
            backingScaleFactor: scale,
            pixelWidth: primaryImg.width,
            pixelHeight: primaryImg.height,
            hasIsolatedWindowLayer: isolated != nil,
            omitWindowShadowByDefault: omitShadow
        )

        var initialDoc = AnnotationDocument()
        if isolated != nil {
            initialDoc.backgroundStyle.windowBackdropMode = .transparent
        }

        guard let record = try? BundleStore.shared.createImageBundle(
            manifest: manifest,
            compositeImage: composite,
            isolatedWindowImage: isolated,
            initialAnnotations: initialDoc
        ) else { return }

        HistoryManager.shared.registerRecord(record)

        // Background OCR indexing so Capture History can search recognized text inside screenshots!
        Task.detached(priority: .utility) {
            let ocrRes = OCREngine.recognize(in: primaryImg)
            if !ocrRes.keepLineBreaksText.isEmpty {
                await MainActor.run {
                    HistoryManager.shared.updateRecognizedText(ocrRes.keepLineBreaksText, for: record.id)
                }
            }
        }

        if AppSettings.shared.autoCopyToClipboard || postAction == .copy {
            let rendered = AnnotationRenderer.render(record: record, document: initialDoc) ?? primaryImg
            ClipboardSyncBus.shared.copyImageToClipboard(rendered, backingScale: scale, captureID: record.id)
        }

        autoSaveToConfiguredFolderIfEnabled(record)
        dispatchPostAction(postAction, for: record)
    }

    private func dispatchPostAction(_ action: AutomationCommand.PostAction, for record: HistoryRecord) {
        switch action {
        case .default:
            if !record.manifest.kind.isVideoOrGIF && AppSettings.shared.postCaptureImageAction == .openAnnotate {
                AnnotateWindowManager.shared.openEditor(for: record)
            } else {
                QuickAccessOverlayController.shared.present(record: record)
            }
        case .copy:
            QuickAccessOverlayController.shared.present(record: record)
        case .save:
            saveRecordInteractive(record)
        case .annotate:
            AnnotateWindowManager.shared.openEditor(for: record)
        case .pin:
            pinHistoryRecord(record)
        }
    }

    private func pinHistoryRecord(_ record: HistoryRecord) {
        let doc = BundleStore.shared.loadAnnotations(in: record.bundleURL)
        if let cg = AnnotationRenderer.render(record: record, document: doc) {
            PinWindowManager.shared.pinImage(cg, backingScale: record.manifest.backingScaleFactor)
        }
    }

    private func autoSaveToConfiguredFolderIfEnabled(_ record: HistoryRecord) {
        let settings = AppSettings.shared
        guard settings.autoSaveToFolder else { return }
        let dirURL = URL(fileURLWithPath: settings.exportFolderPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        if record.manifest.kind.isVideoOrGIF {
            let ext = record.manifest.kind == .gif ? "gif" : "mp4"
            let src = record.manifest.kind == .gif ? record.quickExportGIFURL : record.quickExportVideoURL
            guard FileManager.default.fileExists(atPath: src.path) else { return }
            let fname = FilenameTemplateEngine.formatFilename(
                template: settings.filenameTemplate,
                date: record.manifest.createdAt,
                appName: record.manifest.sourceAppName,
                kind: record.manifest.kind,
                keepRetina2xTag: false,
                fileExtension: ext
            )
            try? FileManager.default.copyItem(at: src, to: dirURL.appendingPathComponent(fname))
        } else {
            let doc = BundleStore.shared.loadAnnotations(in: record.bundleURL)
            guard let cg = AnnotationRenderer.render(record: record, document: doc) else { return }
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
            if let data = try? ImageExporter.encode(
                image: cg,
                format: fmt,
                jpegQuality: settings.jpegQuality,
                backingScale: record.manifest.backingScaleFactor,
                keepRetina2x: settings.keepRetina2x
            ) {
                try? data.write(to: dirURL.appendingPathComponent(fname), options: .atomic)
            }
        }
    }

    public func saveRecordInteractive(_ record: HistoryRecord) {
        let settings = AppSettings.shared
        let savePanel = NSSavePanel()
        if record.manifest.kind.isVideoOrGIF {
            let isGIF = record.manifest.kind == .gif
            savePanel.nameFieldStringValue = FilenameTemplateEngine.formatFilename(
                template: settings.filenameTemplate,
                date: record.manifest.createdAt,
                appName: record.manifest.sourceAppName,
                kind: record.manifest.kind,
                keepRetina2xTag: false,
                fileExtension: isGIF ? "gif" : "mp4"
            )
            guard savePanel.runModal() == .OK, let dst = savePanel.url else { return }
            let src = isGIF ? record.quickExportGIFURL : record.quickExportVideoURL
            try? FileManager.default.removeItem(at: dst)
            try? FileManager.default.copyItem(at: src, to: dst)
        } else {
            let fmt = settings.defaultImageFormat
            savePanel.nameFieldStringValue = FilenameTemplateEngine.formatFilename(
                template: settings.filenameTemplate,
                date: record.manifest.createdAt,
                appName: record.manifest.sourceAppName,
                kind: record.manifest.kind,
                backingScale: record.manifest.backingScaleFactor,
                keepRetina2xTag: settings.keepRetina2x,
                fileExtension: fmt.fileExtension
            )
            guard savePanel.runModal() == .OK, let dst = savePanel.url else { return }
            let doc = BundleStore.shared.loadAnnotations(in: record.bundleURL)
            if let cg = AnnotationRenderer.render(record: record, document: doc),
               let data = try? ImageExporter.encode(
                   image: cg,
                   format: fmt,
                   jpegQuality: settings.jpegQuality,
                   backingScale: record.manifest.backingScaleFactor,
                   keepRetina2x: settings.keepRetina2x
               ) {
                try? data.write(to: dst, options: .atomic)
            }
        }
    }
}
