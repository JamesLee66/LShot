import Foundation
import Combine
import AppKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import Translation
import LShotCore

// MARK: - Custom Floating Panel (Esc to close, Hold Space to compare original)

private final class TranslationFloatingPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onSpaceChanged: ((Bool) -> Void)?
    var onBecomeKey: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func becomeKey() {
        super.becomeKey()
        onBecomeKey?()
    }

    override func resignKey() {
        super.resignKey()
        onSpaceChanged?(false)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            if event.keyCode == 53 { // Escape
                onEscape?()
                return
            }
            if event.keyCode == 49 { // Space
                if !(firstResponder is NSTextView) {
                    if !event.isARepeat {
                        onSpaceChanged?(true)
                    }
                    return
                }
            }
        } else if event.type == .keyUp {
            if event.keyCode == 49 { // Space
                onSpaceChanged?(false)
                if !(firstResponder is NSTextView) {
                    return
                }
            }
        }
        super.sendEvent(event)
    }
}

// MARK: - Session ViewModel (Combine ObservableObject — never @Observable)

@MainActor
public final class TranslationSessionViewModel: ObservableObject {
    public let originalImage: CGImage
    public let captureRect: CGRect
    public let backingScale: CGFloat

    @Published public var renderedImage: CGImage
    @Published public var paragraphs: [TranslationParagraph] = []
    @Published public var detectedSource: SupportedLanguage?
    @Published public var selectedEngine: TranslationEngineKind
    @Published public var targetLanguage: SupportedLanguage
    @Published public var showOriginalToggle: Bool = false
    @Published public var isHoldingSpace: Bool = false
    @Published public var isRecognizing: Bool = true
    @Published public var isTranslating: Bool = false
    @Published public var hasNoText: Bool = false
    @Published public var errorMessage: String?
    @Published public var missingCredentialsEngine: TranslationEngineKind?
    @Published public var copiedFlash: Bool = false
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

    private var requestGeneration: Int = 0
    private var onlineTask: Task<Void, Never>?
    private var ocrTask: Task<Void, Never>?
    private var flashTimer: Timer?
    private var isActive: Bool = true

    public var onPin: ((CGImage, CGRect) -> Void)?
    public var onOpenSettings: (() -> Void)?
    public var onClose: (() -> Void)?

    public init(image: CGImage, captureRect: CGRect, backingScale: CGFloat) {
        self.originalImage = image
        self.captureRect = captureRect
        self.backingScale = max(1.0, backingScale)
        self.renderedImage = image

        let savedEngine = TranslationEngineKind(rawValue: AppSettings.shared.translationEngine) ?? .appleOffline
        if #available(macOS 15.0, *) {
            self.selectedEngine = savedEngine
        } else {
            self.selectedEngine = savedEngine == .appleOffline ? .openAICompatible : savedEngine
        }

        let savedTargetRaw = AppSettings.shared.translationTargetLanguage
        let initialTarget = SupportedLanguage.resolveIdentifier(savedTargetRaw) ?? LocalizationManager.shared.currentLanguage
        self.targetLanguage = initialTarget
    }

    public var isShowingOriginal: Bool {
        showOriginalToggle || isHoldingSpace
    }

    public var displayedImage: CGImage {
        isShowingOriginal ? originalImage : renderedImage
    }

    public var hasFinishedTranslation: Bool {
        !isRecognizing && !isTranslating && !hasNoText && paragraphs.contains {
            !($0.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
    }

    public var allTranslatedText: String {
        paragraphs
            .compactMap { $0.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    public var allOriginalText: String {
        paragraphs
            .map { $0.sourceText.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    public func start() {
        ocrTask?.cancel()
        isRecognizing = true
        isTranslating = false
        hasNoText = false
        errorMessage = nil
        missingCredentialsEngine = nil

        let img = originalImage
        let pixelSize = CGSize(width: img.width, height: img.height)

        ocrTask = Task.detached(priority: .userInitiated) {
            let lines = OCREngine.recognizeLines(in: img)
            let grouped = TranslationParagraphGrouper.group(lines: lines, imagePixelSize: pixelSize)
            let joined = grouped.map(\.sourceText).joined(separator: "\n")
            let detected = TranslationSourceDetector.detect(joined)

            await MainActor.run { [weak self] in
                guard let self, self.isActive else { return }
                self.isRecognizing = false
                self.paragraphs = grouped
                self.detectedSource = detected

                if grouped.isEmpty {
                    self.hasNoText = true
                    return
                }

                let preferred = SupportedLanguage.resolveIdentifier(AppSettings.shared.translationTargetLanguage)
                let resolvedTarget = TranslationTargetResolver.resolve(
                    preferred: preferred,
                    uiLanguage: LocalizationManager.shared.currentLanguage,
                    detectedSource: detected
                )
                self.targetLanguage = resolvedTarget
                self.translateCurrentParagraphs()
            }
        }
    }

    public func teardown() {
        isActive = false
        ocrTask?.cancel()
        onlineTask?.cancel()
        flashTimer?.invalidate()
        flashTimer = nil
    }

    public func selectEngine(_ engine: TranslationEngineKind, persist: Bool = true) {
        if persist {
            AppSettings.shared.translationEngine = engine.rawValue
        }
        selectedEngine = engine
        guard !isRecognizing, !paragraphs.isEmpty else { return }
        translateCurrentParagraphs()
    }

    public func selectTargetLanguage(_ language: SupportedLanguage) {
        AppSettings.shared.translationTargetLanguage = language.rawValue
        targetLanguage = language
        guard !isRecognizing, !paragraphs.isEmpty else { return }
        translateCurrentParagraphs()
    }

    public func useAppleOffline() {
        selectEngine(.appleOffline, persist: false)
    }

    public func retryIfCredentialsAdded() {
        guard let missing = missingCredentialsEngine, missing == selectedEngine else { return }
        if TranslationCredentialStore.hasCredentials(
            for: missing,
            openAIBaseURL: AppSettings.shared.translationOpenAIBaseURL
        ) {
            translateCurrentParagraphs()
        }
    }

    public func translateCurrentParagraphs() {
        guard isActive, !paragraphs.isEmpty else { return }

        onlineTask?.cancel()
        errorMessage = nil
        missingCredentialsEngine = nil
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
                guard let det = detectedSource, det != targetLanguage else { return nil }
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
        let snapshot = paragraphs
        let texts = snapshot.map(\.sourceText)
        let target = targetLanguage

        onlineTask = Task { [weak self] in
            do {
                let translated = try await provider.translate(texts: texts, to: target)
                guard !Task.isCancelled else { return }
                await self?.applyTranslations(translated, to: snapshot, generation: gen)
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
        guard isActive, selectedEngine == .appleOffline, !paragraphs.isEmpty else { return }
        let gen = requestGeneration
        let snapshot = paragraphs
        let requests = snapshot.map {
            TranslationSession.Request(sourceText: $0.sourceText, clientIdentifier: String($0.id))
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
            let ordered: [String] = snapshot.enumerated().map { idx, p in
                if let mapped = byID[String(p.id)] {
                    return mapped
                }
                if idx < responses.count {
                    return responses[idx].targetText
                }
                return p.sourceText
            }
            await applyTranslations(ordered, to: snapshot, generation: gen)
        } catch is CancellationError {
            return
        } catch {
            guard isActive, requestGeneration == gen else { return }
            isTranslating = false
            errorMessage = error.localizedDescription
        }
    }

    private func applyTranslations(
        _ translatedTexts: [String],
        to snapshot: [TranslationParagraph],
        generation: Int
    ) async {
        guard isActive, requestGeneration == generation else { return }
        var updated = snapshot
        for idx in updated.indices where idx < translatedTexts.count {
            updated[idx].translatedText = translatedTexts[idx]
        }

        let base = originalImage
        let finalParagraphs = updated
        let rendered: CGImage = await Task.detached(priority: .userInitiated) {
            TranslatedImageRenderer.render(base: base, paragraphs: finalParagraphs)
        }.value

        guard isActive, requestGeneration == generation else { return }
        self.paragraphs = finalParagraphs
        self.renderedImage = rendered
        self.isTranslating = false
        self.errorMessage = nil
        self.missingCredentialsEngine = nil
    }

    // MARK: - Actions

    public func copyTranslation() {
        let text = allTranslatedText
        guard !text.isEmpty else { return }
        copyStringToPasteboard(text)
    }

    public func copyOriginal() {
        let text = allOriginalText
        guard !text.isEmpty else { return }
        copyStringToPasteboard(text)
    }

    public func copyParagraph(_ paragraph: TranslationParagraph) {
        let text = (paragraph.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? paragraph.sourceText
        guard !text.isEmpty else { return }
        copyStringToPasteboard(text)
    }

    public func copyImage() {
        let img = renderedImage
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        let rep = NSBitmapImageRep(cgImage: img)
        if let png = rep.representation(using: .png, properties: [:]) {
            item.setData(png, forType: .png)
        }
        let nsImg = NSImage(
            cgImage: img,
            size: NSSize(width: CGFloat(img.width) / backingScale, height: CGFloat(img.height) / backingScale)
        )
        if let tiff = nsImg.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        pb.writeObjects([item])
        SoundEffectsPlayer.play(.ocrCopied)
        triggerCopiedFlash()
    }

    public func saveImage() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HH.mm.ss"
        panel.nameFieldStringValue = "LShot-Translate-\(formatter.string(from: Date())).png"
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        let img = renderedImage
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        if CGImageDestinationFinalize(dest) {
            SoundEffectsPlayer.play(.ocrCopied)
            triggerCopiedFlash()
        }
    }

    public func pinImage() {
        let img = renderedImage
        let rect = captureRect
        let pinCallback = onPin
        onClose?()
        pinCallback?(img, rect)
    }

    private func copyStringToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        SoundEffectsPlayer.play(.ocrCopied)
        triggerCopiedFlash()
    }

    private func triggerCopiedFlash() {
        copiedFlash = true
        flashTimer?.invalidate()
        flashTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.copiedFlash = false
            }
        }
    }
}

// MARK: - Floating Overlay Controller (Image Panel + Docked Child Side Panel)

@MainActor
public final class TranslationOverlayController {
    public static let shared = TranslationOverlayController()

    public var onPin: ((CGImage, CGRect) -> Void)?
    public var onOpenSettings: (() -> Void)?

    private var imagePanel: TranslationFloatingPanel?
    private var sidePanel: TranslationFloatingPanel?
    private var viewModel: TranslationSessionViewModel?

    public init() {}

    public func present(image: CGImage, cocoaRect: CGRect?, backingScale: CGFloat = 2.0) {
        OCRCapsuleHUDController.shared.dismiss()
        close()

        let scale = max(1.0, backingScale)
        let screen = resolveScreen(for: cocoaRect)
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        let imageFrame = computeImageFrame(
            image: image,
            cocoaRect: cocoaRect,
            backingScale: scale,
            visibleFrame: visible
        )
        let sideFrame = computeSideFrame(
            imageFrame: imageFrame,
            visibleFrame: visible
        )

        let vm = TranslationSessionViewModel(image: image, captureRect: imageFrame, backingScale: scale)
        vm.onPin = onPin
        vm.onOpenSettings = onOpenSettings
        vm.onClose = { [weak self] in
            self?.close()
        }
        self.viewModel = vm

        let imgPanel = TranslationFloatingPanel(
            contentRect: imageFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        imgPanel.isFloatingPanel = true
        imgPanel.hidesOnDeactivate = false
        imgPanel.becomesKeyOnlyIfNeeded = false
        imgPanel.isReleasedWhenClosed = false
        imgPanel.level = .floating
        imgPanel.isOpaque = false
        imgPanel.backgroundColor = .clear
        imgPanel.hasShadow = true
        imgPanel.isMovableByWindowBackground = true
        imgPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        imgPanel.onEscape = { [weak self] in self?.close() }
        imgPanel.onSpaceChanged = { [weak vm] holding in
            vm?.isHoldingSpace = holding
        }
        imgPanel.onBecomeKey = { [weak vm] in
            vm?.retryIfCredentialsAdded()
        }
        imgPanel.contentView = NSHostingView(rootView: TranslationImagePanelView(vm: vm))

        let sPanel = TranslationFloatingPanel(
            contentRect: sideFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        sPanel.isFloatingPanel = true
        sPanel.hidesOnDeactivate = false
        sPanel.becomesKeyOnlyIfNeeded = false
        sPanel.isReleasedWhenClosed = false
        sPanel.level = .floating
        sPanel.isOpaque = false
        sPanel.backgroundColor = .clear
        sPanel.hasShadow = true
        sPanel.isMovableByWindowBackground = false
        sPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        sPanel.onEscape = { [weak self] in self?.close() }
        sPanel.onSpaceChanged = { [weak vm] holding in
            vm?.isHoldingSpace = holding
        }
        sPanel.onBecomeKey = { [weak vm] in
            vm?.retryIfCredentialsAdded()
        }
        sPanel.contentView = NSHostingView(rootView: TranslationSidePanelView(vm: vm))

        imgPanel.addChildWindow(sPanel, ordered: .above)

        self.imagePanel = imgPanel
        self.sidePanel = sPanel

        imgPanel.makeKeyAndOrderFront(nil)
        sPanel.orderFront(nil)
        vm.start()
    }

    public func close() {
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

    private func resolveScreen(for rect: CGRect?) -> NSScreen? {
        if let rect {
            if let match = NSScreen.screens.first(where: { $0.frame.intersects(rect) }) {
                return match
            }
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
        let maxW = visibleFrame.width * 0.70
        let maxH = visibleFrame.height * 0.70
        let ratio = min(1.0, min(maxW / naturalW, maxH / naturalH))
        let finalW = max(160, floor(naturalW * ratio))
        let finalH = max(120, floor(naturalH * ratio))

        let totalWithSide = finalW + 10 + 340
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
        let sideW: CGFloat = 340
        let maxSideH = max(360, visibleFrame.height - 40)
        let sideH = min(max(imageFrame.height, 360), maxSideH)
        let gap: CGFloat = 10
        let margin: CGFloat = 12

        let clampY: (CGFloat) -> CGFloat = { rawY in
            let lower = visibleFrame.minY + margin
            let upper = max(lower, visibleFrame.maxY - sideH - margin)
            return min(max(rawY, lower), upper)
        }

        // 1. Prefer docking right of the image
        let rightX = imageFrame.maxX + gap
        if rightX + sideW <= visibleFrame.maxX - 4 {
            let y = clampY(imageFrame.maxY - sideH)
            return CGRect(x: rightX, y: y, width: sideW, height: sideH)
        }

        // 2. Fallback left of the image
        let leftX = imageFrame.minX - gap - sideW
        if leftX >= visibleFrame.minX + 4 {
            let y = clampY(imageFrame.maxY - sideH)
            return CGRect(x: leftX, y: y, width: sideW, height: sideH)
        }

        // 3. Fallback below the image
        let belowX = min(max(imageFrame.minX, visibleFrame.minX + margin), max(visibleFrame.minX + margin, visibleFrame.maxX - sideW - margin))
        let availableBelow = max(240, imageFrame.minY - gap - (visibleFrame.minY + margin))
        let belowH = min(sideH, availableBelow)
        let belowY = max(visibleFrame.minY + margin, imageFrame.minY - gap - belowH)
        return CGRect(x: belowX, y: belowY, width: sideW, height: belowH)
    }
}

// MARK: - In-Place Image Panel View

private struct TranslationImagePanelView: View {
    @ObservedObject var vm: TranslationSessionViewModel
    @ObservedObject private var l10n = LocalizationManager.shared

    var body: some View {
        let _ = l10n.revision
        ZStack(alignment: .bottomLeading) {
            Image(decorative: vm.displayedImage, scale: vm.backingScale)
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
            } else if vm.hasFinishedTranslation {
                HStack(spacing: 5) {
                    Image(systemName: vm.isShowingOriginal ? "eye.fill" : "space")
                        .font(.system(size: 10, weight: .semibold))
                    Text(vm.isShowingOriginal ? l10n.tr(.translateShowOriginal) : l10n.tr(.translateHoldSpaceHint))
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    (vm.isShowingOriginal ? Color.accentColor.opacity(0.88) : Color.black.opacity(0.66)),
                    in: Capsule()
                )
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

// MARK: - Side Panel View (Owns SwiftUI `.translationTask`)

private struct TranslationSidePanelView: View {
    @ObservedObject var vm: TranslationSessionViewModel
    @ObservedObject private var l10n = LocalizationManager.shared

    var body: some View {
        let _ = l10n.revision
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                headerBar
                Divider()

                if let missingEngine = vm.missingCredentialsEngine {
                    missingCredentialsBanner(for: missingEngine)
                    Divider()
                } else if let errorMsg = vm.errorMessage {
                    errorBanner(message: errorMsg)
                    Divider()
                }

                contentArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()
                footerBar
            }

            if vm.copiedFlash {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(l10n.tr(.translateCopiedToast))
                        .font(.system(size: 12, weight: .semibold))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(.ultraThickMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                .padding(.bottom, 68)
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
        }
        .animation(.easeOut(duration: 0.16), value: vm.copiedFlash)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .modifier(OverlayAppleTranslationModifier(vm: vm))
    }

    private var headerBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Picker(
                    "",
                    selection: Binding(
                        get: { vm.selectedEngine },
                        set: { vm.selectEngine($0, persist: true) }
                    )
                ) {
                    ForEach(TranslationEngineKind.allCases) { kind in
                        Text(l10n.tr(kind.titleKey)).tag(kind)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: .infinity)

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
                .frame(width: 112)

                Button {
                    vm.showOriginalToggle.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: vm.isShowingOriginal ? "eye.fill" : "eye")
                            .font(.system(size: 11))
                        Text(l10n.tr(.translateShowOriginal))
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(vm.isShowingOriginal ? .accentColor : nil)
            }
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
            if vm.selectedEngine.isOnline {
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

    @ViewBuilder
    private var contentArea: some View {
        if vm.isRecognizing {
            VStack(spacing: 10) {
                ProgressView()
                Text(l10n.tr(.translateStatusRecognizing))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if vm.hasNoText {
            VStack(spacing: 8) {
                Image(systemName: "text.viewfinder")
                    .font(.system(size: 24))
                    .foregroundStyle(.secondary)
                Text(l10n.tr(.translateNoTextFound))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if vm.isTranslating {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(l10n.tr(.translateStatusTranslating))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.bottom, 2)
                    }

                    ForEach(vm.paragraphs) { paragraph in
                        paragraphCard(paragraph)
                    }
                }
                .padding(12)
            }
        }
    }

    private func paragraphCard(_ paragraph: TranslationParagraph) -> some View {
        let primaryText: String = {
            if vm.isShowingOriginal {
                return paragraph.sourceText
            }
            if let translated = paragraph.translatedText, !translated.isEmpty {
                return translated
            }
            return paragraph.sourceText
        }()

        let showSecondarySource = !vm.isShowingOriginal
            && (paragraph.translatedText?.isEmpty == false)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 6) {
                Text(primaryText)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    vm.copyParagraph(paragraph)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(l10n.tr(.actionCopy))
            }

            if showSecondarySource {
                Text(paragraph.sourceText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private var footerBar: some View {
        VStack(spacing: 7) {
            HStack(spacing: 6) {
                Button {
                    vm.copyTranslation()
                } label: {
                    Label(l10n.tr(.translateCopyTranslation), systemImage: "doc.on.doc.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(vm.allTranslatedText.isEmpty)

                Button {
                    vm.copyOriginal()
                } label: {
                    Text(l10n.tr(.translateCopyOriginal))
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(vm.allOriginalText.isEmpty)
            }

            HStack(spacing: 6) {
                Button(l10n.tr(.translateCopyImage)) {
                    vm.copyImage()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(l10n.tr(.translateSaveImage)) {
                    vm.saveImage()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(l10n.tr(.translatePinImage)) {
                    vm.pinImage()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer(minLength: 4)

                Button {
                    vm.onClose?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(l10n.tr(.actionClose))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

private struct OverlayAppleTranslationModifier: ViewModifier {
    @ObservedObject var vm: TranslationSessionViewModel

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
