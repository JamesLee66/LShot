import Foundation
import Combine
import AppKit
import SwiftUI
import Translation
import LShotCore

// MARK: - Non-Activating Floating Panel (Esc closes immediately even from inside NSTextView)

private final class OCRFloatingPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onBecomeKey: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func becomeKey() {
        super.becomeKey()
        onBecomeKey?()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && event.keyCode == 53 { // Escape
            onEscape?()
            return
        }
        super.sendEvent(event)
    }
}

// MARK: - Native Scrollable / Word-Selectable / Editable NSTextView Wrapper

private struct OCREditableTextView: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = NSTextView()
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        textView.textColor = NSColor.labelColor
        textView.insertionPointColor = NSColor.controlAccentColor
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: scrollView.contentSize.width,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.delegate = context.coordinator
        textView.string = text

        scrollView.documentView = textView
        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        if textView.string != text {
            context.coordinator.isProgrammaticUpdate = true
            let selected = textView.selectedRanges
            textView.string = text
            if let firstRange = selected.first?.rangeValue,
               firstRange.location + firstRange.length <= (text as NSString).length {
                textView.selectedRanges = selected
            }
            context.coordinator.isProgrammaticUpdate = false
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        weak var textView: NSTextView?
        var isProgrammaticUpdate = false

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticUpdate, let tv = notification.object as? NSTextView else { return }
            text.wrappedValue = tv.string
        }
    }
}

// MARK: - OCR Session ViewModel (Combine ObservableObject — Unit-Testable)

@MainActor
public final class OCRSessionViewModel: ObservableObject {
    public let capturedImage: CGImage?
    public let backingScale: CGFloat

    @Published public private(set) var currentResult: OCRRecognitionResult?
    @Published public private(set) var selectedMode: OCRFormattingMode = .smartParagraph
    @Published public var editableText: String = ""
    @Published public private(set) var isRecognizing: Bool = false
    @Published public private(set) var isTranslating: Bool = false
    @Published public private(set) var isShowingTranslation: Bool = false
    @Published public private(set) var translatedText: String?
    @Published public var selectedEngine: TranslationEngineKind
    @Published public var targetLanguage: SupportedLanguage
    @Published public var errorMessage: String?
    @Published public var missingCredentialsEngine: TranslationEngineKind?
    @Published public private(set) var appleConfigTick: Int = 0
    private var appleConfigurationStorage: Any?

    @available(macOS 15.0, *)
    public var appleConfiguration: TranslationSession.Configuration? {
        get { appleConfigurationStorage as? TranslationSession.Configuration }
        set {
            appleConfigurationStorage = newValue
            appleConfigTick &+= 1
        }
    }

    private var sourceSnapshotBeforeTranslation: String = ""
    private var pendingTranslationLines: [String] = []
    private var pendingLineIndices: [Int] = []
    private var totalLineSlots: Int = 0
    private var detectedSource: SupportedLanguage?
    private var didManuallyPickTarget: Bool = false
    private var requestGeneration: Int = 0
    private var ocrTask: Task<Void, Never>?
    private var onlineTask: Task<Void, Never>?
    private var isActive: Bool = true

    public var writeClipboardHandler: ((String) -> Void)?
    public var onOpenSettings: (() -> Void)?
    public var onClose: (() -> Void)?

    public init(image: CGImage?, backingScale: CGFloat = 2.0) {
        self.capturedImage = image
        self.backingScale = max(1.0, backingScale)
        let initialEngine = TranslationEngineKind(rawValue: AppSettings.shared.translationEngine) ?? .appleOffline
        if #available(macOS 15.0, *) {
            self.selectedEngine = initialEngine
        } else {
            self.selectedEngine = initialEngine == .appleOffline ? .openAICompatible : initialEngine
        }
        let savedTarget = AppSettings.shared.translationTargetLanguage
        self.targetLanguage = SupportedLanguage.resolveIdentifier(savedTarget) ?? LocalizationManager.shared.currentLanguage
    }

    public func startRecognition(forcedKeepLineBreaks: Bool?) {
        guard let img = capturedImage else { return }
        ocrTask?.cancel()
        isRecognizing = true
        errorMessage = nil
        missingCredentialsEngine = nil

        ocrTask = Task.detached(priority: .userInitiated) {
            let result = OCREngine.recognize(in: img)
            await MainActor.run { [weak self] in
                guard let self, self.isActive else { return }
                self.isRecognizing = false
                self.applyRecognitionResult(result, forcedKeepLineBreaks: forcedKeepLineBreaks)
            }
        }
    }

    public func applyRecognitionResult(_ result: OCRRecognitionResult, forcedKeepLineBreaks: Bool? = nil) {
        self.currentResult = result
        self.isRecognizing = false
        if let forced = forcedKeepLineBreaks {
            self.selectedMode = forced ? .keepLineBreaks : .smartParagraph
        } else {
            self.selectedMode = result.recommendedMode
        }
        self.isShowingTranslation = false
        self.translatedText = nil

        let text = Self.resolvedText(for: selectedMode, in: result)
        self.editableText = text
        self.sourceSnapshotBeforeTranslation = text
        if !text.isEmpty {
            writeToClipboard(text)
            SoundEffectsPlayer.play(.ocrCopied)
        }
    }

    public func selectFormattingMode(_ mode: OCRFormattingMode) {
        selectedMode = mode
        isShowingTranslation = false
        guard let res = currentResult else { return }
        let text = Self.resolvedText(for: mode, in: res)
        editableText = text
        sourceSnapshotBeforeTranslation = text
        if !text.isEmpty {
            writeToClipboard(text)
        }
    }

    public func toggleOriginalVsTranslation(showTranslation: Bool) {
        guard let translated = translatedText, !translated.isEmpty else { return }
        isShowingTranslation = showTranslation
        let nextText = showTranslation ? translated : sourceSnapshotBeforeTranslation
        editableText = nextText
        if !nextText.isEmpty {
            writeToClipboard(nextText)
        }
    }

    public func copyAllAndClose() {
        let payload = editableText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (currentResult?.qrPayloads.first ?? "")
            : editableText
        if !payload.isEmpty {
            writeToClipboard(payload)
            SoundEffectsPlayer.play(.ocrCopied)
        }
        onClose?()
    }

    public func selectTargetLanguage(_ language: SupportedLanguage) {
        didManuallyPickTarget = true
        AppSettings.shared.translationTargetLanguage = language.rawValue
        targetLanguage = language
        if isShowingTranslation || isTranslating || translatedText != nil {
            translateInPanel()
        }
    }

    public func useAppleOffline() {
        selectedEngine = .appleOffline
        translateInPanel()
    }

    public func retryIfCredentialsAdded() {
        guard let missing = missingCredentialsEngine, missing == selectedEngine else { return }
        if TranslationCredentialStore.hasCredentials(
            for: missing,
            openAIBaseURL: AppSettings.shared.translationOpenAIBaseURL
        ) {
            translateInPanel()
        }
    }

    /// Translates the recognized OCR text and places the translated result directly into `editableText` inside the OCR floating window.
    public func translateInPanel() {
        guard isActive else { return }
        onlineTask?.cancel()
        errorMessage = nil
        missingCredentialsEngine = nil

        let rawSource: String
        if !isShowingTranslation && !editableText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sourceSnapshotBeforeTranslation = editableText
            rawSource = editableText
        } else if !sourceSnapshotBeforeTranslation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawSource = sourceSnapshotBeforeTranslation
        } else if let res = currentResult {
            rawSource = Self.resolvedText(for: selectedMode, in: res)
            sourceSnapshotBeforeTranslation = rawSource
        } else {
            return
        }

        let allLines = rawSource.components(separatedBy: "\n")
        var nonEmptyLines: [String] = []
        var nonEmptySlotIndices: [Int] = []
        for (idx, line) in allLines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                nonEmptyLines.append(trimmed)
                nonEmptySlotIndices.append(idx)
            }
        }
        guard !nonEmptyLines.isEmpty else { return }

        self.totalLineSlots = allLines.count
        self.pendingTranslationLines = nonEmptyLines
        self.pendingLineIndices = nonEmptySlotIndices

        let detected = TranslationSourceDetector.detect(rawSource)
        self.detectedSource = detected
        if !didManuallyPickTarget {
            let preferred = SupportedLanguage.resolveIdentifier(AppSettings.shared.translationTargetLanguage)
            self.targetLanguage = TranslationTargetResolver.resolve(
                preferred: preferred,
                uiLanguage: LocalizationManager.shared.currentLanguage,
                detectedSource: detected
            )
        }

        requestGeneration &+= 1
        let gen = requestGeneration

        if selectedEngine == .appleOffline {
            guard #available(macOS 15.0, *) else {
                isTranslating = false
                errorMessage = "Apple Offline Translation requires macOS 15.0+. Please select an online engine."
                return
            }
            isTranslating = true
            let targetLang = TranslationLanguageMapper.apple(targetLanguage)
            let sourceLang: Locale.Language? = {
                guard let det = detected, det != targetLanguage else { return nil }
                return TranslationLanguageMapper.apple(det)
            }()

            if var existing = appleConfiguration,
               existing.source == sourceLang && existing.target == targetLang {
                existing.invalidate()
                appleConfiguration = existing
            } else {
                appleConfiguration = TranslationSession.Configuration(
                    source: sourceLang,
                    target: targetLang
                )
            }
            return
        }

        let baseURL = AppSettings.shared.translationOpenAIBaseURL
        let model = AppSettings.shared.translationOpenAIModel
        let provider: OnlineTranslationProvider
        do {
            provider = try OnlineTranslationProviderFactory.make(
                selectedEngine,
                openAIBaseURL: baseURL,
                openAIModel: model
            )
        } catch let err as LShotIntelligence.TranslationError {
            isTranslating = false
            if case .missingCredentials(let missingKind) = err {
                missingCredentialsEngine = missingKind
            } else {
                errorMessage = err.localizedDescription
            }
            return
        } catch {
            isTranslating = false
            errorMessage = error.localizedDescription
            return
        }

        isTranslating = true
        let linesToSend = nonEmptyLines
        let target = targetLanguage

        onlineTask = Task { [weak self] in
            do {
                let translated = try await provider.translate(texts: linesToSend, to: target)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    self?.commitTranslatedLines(translated, generation: gen)
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.isActive, self.requestGeneration == gen else { return }
                    self.isTranslating = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    @available(macOS 15.0, *)
    public func handleAppleTranslation(session: TranslationSession) async {
        guard isActive, selectedEngine == .appleOffline, !pendingTranslationLines.isEmpty else { return }
        let gen = requestGeneration
        let lines = pendingTranslationLines
        let requests = lines.enumerated().map { idx, text in
            TranslationSession.Request(sourceText: text, clientIdentifier: String(idx))
        }

        do {
            let responses = try await session.translations(from: requests)
            guard !Task.isCancelled, isActive, requestGeneration == gen else { return }
            var byID: [String: String] = [:]
            for r in responses {
                if let cid = r.clientIdentifier {
                    byID[cid] = r.targetText
                }
            }
            let ordered: [String] = lines.enumerated().map { idx, fallback in
                if let mapped = byID[String(idx)] {
                    return mapped
                }
                if idx < responses.count {
                    return responses[idx].targetText
                }
                return fallback
            }
            commitTranslatedLines(ordered, generation: gen)
        } catch is CancellationError {
            return
        } catch {
            guard isActive, requestGeneration == gen else { return }
            isTranslating = false
            errorMessage = error.localizedDescription
        }
    }

    public func teardown() {
        isActive = false
        ocrTask?.cancel()
        onlineTask?.cancel()
    }

    private func commitTranslatedLines(_ translatedLines: [String], generation: Int) {
        guard isActive, requestGeneration == generation else { return }
        var rebuilt = Array(repeating: "", count: max(totalLineSlots, 1))
        for (offset, slotIdx) in pendingLineIndices.enumerated() where slotIdx < rebuilt.count {
            if offset < translatedLines.count {
                rebuilt[slotIdx] = translatedLines[offset]
            }
        }
        let joined = rebuilt.joined(separator: "\n")
        self.translatedText = joined
        self.isShowingTranslation = true
        self.editableText = joined
        self.isTranslating = false
        self.errorMessage = nil
        self.missingCredentialsEngine = nil
        if !joined.isEmpty {
            writeToClipboard(joined)
        }
    }

    private static func resolvedText(for mode: OCRFormattingMode, in result: OCRRecognitionResult) -> String {
        let primary = result.text(for: mode)
        if !primary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return primary
        }
        return result.qrPayloads.first ?? ""
    }

    private func writeToClipboard(_ text: String) {
        if let custom = writeClipboardHandler {
            custom(text)
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}

// MARK: - In-Place Image + Persistent OCR Text Result Floating Window Controller

@MainActor
public final class OCRCapsuleHUDController: ObservableObject {
    public static let shared = OCRCapsuleHUDController()

    public var onOpenSettings: (() -> Void)?

    public var currentResult: OCRRecognitionResult? {
        viewModel?.currentResult
    }

    private var imagePanel: OCRFloatingPanel?
    private var sidePanel: OCRFloatingPanel?
    private var viewModel: OCRSessionViewModel?

    public init() {}

    public func processImageAndPresent(
        _ image: CGImage,
        cocoaRect: CGRect? = nil,
        backingScale: CGFloat = 2.0,
        forcedKeepLineBreaks: Bool? = nil
    ) {
        TranslationOverlayController.shared.close()
        dismiss()

        let scale = max(1.0, backingScale)
        let vm = OCRSessionViewModel(image: image, backingScale: scale)
        vm.onOpenSettings = onOpenSettings
        vm.onClose = { [weak self] in
            self?.dismiss()
        }
        self.viewModel = vm

        presentPanels(image: image, cocoaRect: cocoaRect, backingScale: scale, vm: vm)
        vm.startRecognition(forcedKeepLineBreaks: forcedKeepLineBreaks)
    }

    public func present(
        image: CGImage? = nil,
        result: OCRRecognitionResult,
        cocoaRect: CGRect? = nil,
        backingScale: CGFloat = 2.0,
        forcedKeepLineBreaks: Bool? = nil
    ) {
        TranslationOverlayController.shared.close()
        dismiss()

        let scale = max(1.0, backingScale)
        let vm = OCRSessionViewModel(image: image, backingScale: scale)
        vm.onOpenSettings = onOpenSettings
        vm.onClose = { [weak self] in
            self?.dismiss()
        }
        self.viewModel = vm

        presentPanels(image: image, cocoaRect: cocoaRect, backingScale: scale, vm: vm)
        vm.applyRecognitionResult(result, forcedKeepLineBreaks: forcedKeepLineBreaks)
    }

    public func dismiss() {
        TooltipCenter.shared.hideAll()
        viewModel?.teardown()
        viewModel = nil
        if let sPanel = sidePanel {
            imagePanel?.removeChildWindow(sPanel)
            sPanel.orderOut(nil)
        }
        imagePanel?.orderOut(nil)
        sidePanel = nil
        imagePanel = nil
    }

    private func presentPanels(
        image: CGImage?,
        cocoaRect: CGRect?,
        backingScale: CGFloat,
        vm: OCRSessionViewModel
    ) {
        let screen = resolveScreen(for: cocoaRect)
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        if let image {
            let imageFrame = computeImageFrame(
                image: image,
                cocoaRect: cocoaRect,
                backingScale: backingScale,
                visibleFrame: visible
            )
            let sideFrame = computeSideFrame(imageFrame: imageFrame, visibleFrame: visible)

            let imgPanel = makeFloatingPanel(frame: imageFrame, movableByBackground: true, vm: vm)
            imgPanel.contentView = NSHostingView(rootView: OCRImagePanelView(image: image, vm: vm))

            let sPanel = makeFloatingPanel(frame: sideFrame, movableByBackground: false, vm: vm)
            sPanel.contentView = NSHostingView(rootView: OCRSidePanelView(vm: vm))

            imgPanel.addChildWindow(sPanel, ordered: .above)
            self.imagePanel = imgPanel
            self.sidePanel = sPanel

            imgPanel.orderFrontRegardless()
            sPanel.makeKeyAndOrderFront(nil)
        } else {
            let sideW: CGFloat = 380
            let sideH: CGFloat = 400
            let soloFrame = CGRect(
                x: floor(visible.midX - sideW * 0.5),
                y: floor(visible.midY - sideH * 0.5),
                width: sideW,
                height: sideH
            )
            let sPanel = makeFloatingPanel(frame: soloFrame, movableByBackground: false, vm: vm)
            sPanel.contentView = NSHostingView(rootView: OCRSidePanelView(vm: vm))
            self.sidePanel = sPanel
            sPanel.makeKeyAndOrderFront(nil)
        }
    }

    private func makeFloatingPanel(
        frame: CGRect,
        movableByBackground: Bool,
        vm: OCRSessionViewModel
    ) -> OCRFloatingPanel {
        let p = OCRFloatingPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = false
        p.isReleasedWhenClosed = false
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = movableByBackground
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.onEscape = { [weak self] in self?.dismiss() }
        p.onBecomeKey = { [weak vm] in vm?.retryIfCredentialsAdded() }
        return p
    }

    private func resolveScreen(for rect: CGRect?) -> NSScreen? {
        if let rect, let match = NSScreen.screens.first(where: { $0.frame.intersects(rect) }) {
            return match
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func computeImageFrame(
        image: CGImage,
        cocoaRect: CGRect?,
        backingScale: CGFloat,
        visibleFrame: CGRect
    ) -> CGRect {
        if let rect = cocoaRect, rect.width >= 16, rect.height >= 16 {
            return rect
        }
        let naturalW = max(80, CGFloat(image.width) / backingScale)
        let naturalH = max(60, CGFloat(image.height) / backingScale)
        let maxW = visibleFrame.width * 0.68
        let maxH = visibleFrame.height * 0.70
        let ratio = min(1.0, min(maxW / naturalW, maxH / naturalH))
        let finalW = max(160, floor(naturalW * ratio))
        let finalH = max(120, floor(naturalH * ratio))

        let sideW: CGFloat = 360
        let totalWithSide = finalW + 10 + sideW
        let originX: CGFloat
        if totalWithSide <= visibleFrame.width - 24 {
            originX = floor(visibleFrame.midX - totalWithSide * 0.5)
        } else {
            originX = floor(visibleFrame.midX - finalW * 0.5)
        }
        let originY = floor(visibleFrame.midY - finalH * 0.5)
        return CGRect(x: originX, y: originY, width: finalW, height: finalH)
    }

    private func computeSideFrame(imageFrame: CGRect, visibleFrame: CGRect) -> CGRect {
        let sideW: CGFloat = 360
        let maxSideH = max(360, visibleFrame.height - 40)
        let sideH = min(max(imageFrame.height, 360), maxSideH)
        let gap: CGFloat = 10
        let margin: CGFloat = 12

        let clampY: (CGFloat) -> CGFloat = { rawY in
            let lower = visibleFrame.minY + margin
            let upper = max(lower, visibleFrame.maxY - sideH - margin)
            return min(max(rawY, lower), upper)
        }

        let rightX = imageFrame.maxX + gap
        if rightX + sideW <= visibleFrame.maxX - 4 {
            return CGRect(x: rightX, y: clampY(imageFrame.maxY - sideH), width: sideW, height: sideH)
        }

        let leftX = imageFrame.minX - gap - sideW
        if leftX >= visibleFrame.minX + 4 {
            return CGRect(x: leftX, y: clampY(imageFrame.maxY - sideH), width: sideW, height: sideH)
        }

        let belowX = min(
            max(imageFrame.minX, visibleFrame.minX + margin),
            max(visibleFrame.minX + margin, visibleFrame.maxX - sideW - margin)
        )
        let availableBelow = max(240, imageFrame.minY - gap - (visibleFrame.minY + margin))
        let belowH = min(sideH, availableBelow)
        let belowY = max(visibleFrame.minY + margin, imageFrame.minY - gap - belowH)
        return CGRect(x: belowX, y: belowY, width: sideW, height: belowH)
    }
}

// MARK: - In-Place Captured Image Panel View

private struct OCRImagePanelView: View {
    let image: CGImage
    @ObservedObject var vm: OCRSessionViewModel
    @ObservedObject private var l10n = LocalizationManager.shared

    var body: some View {
        let _ = l10n.revision
        ZStack(alignment: .bottomLeading) {
            Image(decorative: image, scale: vm.backingScale)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()

            if vm.isRecognizing || vm.isTranslating {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                    Text(l10n.tr(vm.isRecognizing ? .translateStatusRecognizing : .translateStatusTranslating))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.72), in: Capsule())
                .padding(8)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color.white.opacity(0.32), lineWidth: 1)
        )
    }
}

// MARK: - Persistent OCR Text Result Floating Panel View (With In-Panel One-Click Translate)

private struct OCRSidePanelView: View {
    @ObservedObject var vm: OCRSessionViewModel
    @ObservedObject private var l10n = LocalizationManager.shared

    var body: some View {
        let _ = l10n.revision
        VStack(spacing: 0) {
            headerSection
            Divider()

            if let missingEngine = vm.missingCredentialsEngine {
                missingCredentialsBanner(for: missingEngine)
                Divider()
            } else if let err = vm.errorMessage {
                errorBanner(message: err)
                Divider()
            }

            bodySection
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let qr = vm.currentResult?.qrPayloads.first {
                Divider()
                qrBar(qr: qr)
            }

            Divider()
            footerSection
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .modifier(OCRAppleTranslationModifier(vm: vm))
    }

    private var headerSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text.viewfinder")
                    .foregroundStyle(.green)
                    .font(.system(size: 14, weight: .bold))

                Text(l10n.tr(.ocrCopiedToastTitle))
                    .font(.system(size: 12, weight: .bold))

                Text("· \(l10n.tr(.ocrCharactersCountFormat, vm.editableText.count))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button {
                    vm.onClose?()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .lshotTooltip(l10n.tr(.actionClose), shortcut: "Esc")
            }

            Picker(
                "",
                selection: Binding(
                    get: { vm.selectedMode },
                    set: { vm.selectFormattingMode($0) }
                )
            ) {
                Text(l10n.tr(.ocrModeSmartParagraph)).tag(OCRFormattingMode.smartParagraph)
                Text(l10n.tr(.ocrModeKeepLineBreaks)).tag(OCRFormattingMode.keepLineBreaks)
                Text(l10n.tr(.ocrModeTableTSV)).tag(OCRFormattingMode.tableTSV)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .disabled(vm.isRecognizing || vm.currentResult?.isEmpty == true)

            if vm.translatedText != nil || vm.isTranslating {
                HStack(spacing: 6) {
                    if vm.translatedText != nil {
                        Picker(
                            "",
                            selection: Binding(
                                get: { vm.isShowingTranslation },
                                set: { vm.toggleOriginalVsTranslation(showTranslation: $0) }
                            )
                        ) {
                            Text(l10n.tr(.ocrShowingTranslationBadge)).tag(true)
                            Text(l10n.tr(.translateShowOriginal)).tag(false)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .frame(width: 132)
                    }

                    Spacer(minLength: 4)

                    Picker(
                        "",
                        selection: Binding(
                            get: { vm.targetLanguage },
                            set: { vm.selectTargetLanguage($0) }
                        )
                    ) {
                        ForEach(SupportedLanguage.allCases) { lang in
                            Text(lang.nativeDisplayName).tag(lang)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 120)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var bodySection: some View {
        if vm.isRecognizing {
            VStack(spacing: 10) {
                ProgressView()
                Text(l10n.tr(.translateStatusRecognizing))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if vm.currentResult?.isEmpty == true && vm.editableText.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "text.viewfinder")
                    .font(.system(size: 24))
                    .foregroundStyle(.secondary)
                Text(l10n.tr(.ocrEmptyResult))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ZStack(alignment: .topTrailing) {
                OCREditableTextView(text: $vm.editableText)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.primary.opacity(0.045))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                    .padding(10)

                if vm.isTranslating {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(l10n.tr(.translateStatusTranslating))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.ultraThickMaterial, in: Capsule())
                    .padding(18)
                }
            }
        }
    }

    private func qrBar(qr: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "qrcode")
                .foregroundStyle(.cyan)
                .font(.system(size: 12))
            Text(l10n.tr(.ocrQRDetectedFormat, qr))
                .font(.system(size: 11))
                .lineLimit(1)
            Spacer(minLength: 4)
            if let url = URL(string: qr), url.scheme != nil {
                Button(l10n.tr(.ocrOpenLink)) {
                    NSWorkspace.shared.open(url)
                }
                .controlSize(.mini)
            }
            Button(l10n.tr(.ocrCopyLink)) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(qr, forType: .string)
                SoundEffectsPlayer.play(.ocrCopied)
            }
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var footerSection: some View {
        HStack(spacing: 8) {
            Button {
                vm.copyAllAndClose()
            } label: {
                Label(l10n.tr(.ocrCopyAllAndClose), systemImage: "doc.on.doc.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(vm.isRecognizing || (vm.editableText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (vm.currentResult?.qrPayloads.isEmpty ?? true)))

            Button {
                vm.translateInPanel()
            } label: {
                Label(l10n.tr(.ocrTranslateButton), systemImage: "character.bubble")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(vm.isRecognizing || vm.isTranslating || vm.editableText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button {
                vm.onClose?()
            } label: {
                Text("\(l10n.tr(.actionClose)) (Esc)")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func missingCredentialsBanner(for engine: TranslationEngineKind) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "key.fill")
                    .foregroundStyle(.orange)
                    .font(.system(size: 12))
                Text(l10n.tr(.translateMissingKeyFormat, l10n.tr(engine.titleKey)))
                    .font(.system(size: 11.5, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button(l10n.tr(.menuSettings)) {
                    vm.onOpenSettings?()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button(l10n.tr(.translateUseAppleOffline)) {
                    vm.useAppleOffline()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.10))
    }

    private func errorBanner(message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.system(size: 12))
                Text(l10n.tr(.translateErrorFormat, message))
                    .font(.system(size: 11.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if #available(macOS 15.0, *), vm.selectedEngine.isOnline {
                Button(l10n.tr(.translateUseAppleOffline)) {
                    vm.useAppleOffline()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.red.opacity(0.10))
    }
}

private struct OCRAppleTranslationModifier: ViewModifier {
    @ObservedObject var vm: OCRSessionViewModel

    func body(content: Content) -> some View {
        let _ = vm.appleConfigTick
        if #available(macOS 15.0, *) {
            content.translationTask(vm.appleConfiguration) { session in
                await vm.handleAppleTranslation(session: session)
            }
        } else {
            content
        }
    }
}
