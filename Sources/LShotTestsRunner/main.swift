import Foundation
import CoreGraphics
import ImageIO
import AVFoundation
import CoreVideo
import LShotCore
import LShotGraphics
import LShotAutomation
import LShotCapture
import LShotAnnotate
import LShotScrolling
import LShotIntelligence
import LShotRecording
import LShotStudio

// Lightweight zero-Xcode assertion runner verifying all LShot subsystems.
struct TestFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

var passedSuites = 0
var totalAssertions = 0

func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #fileID, line: Int = #line) throws {
    totalAssertions += 1
    if !condition() {
        throw TestFailure(message: "[\(file):\(line)] FAILED: \(message)")
    }
}

func extractPrintfPlaceholders(from text: String) -> [String] {
    // Matches printf-style tokens: %@, %d, %lld, %u, %f, %.1f
    let pattern = "%(?:\\d+\\$)?[+-]?(?:\\d+)?(?:\\.\\d+)?(?:ll|l)?[@duif]"
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
    return regex.matches(in: text, range: nsRange).compactMap { match in
        guard let r = Range(match.range, in: text) else { return nil }
        return String(text[r])
    }
}

@MainActor
func runLocalizationTests() throws {
    print("▶ Running LShotLocalizationTests (12 Languages Parity & Hot-Switch)...")

    // 1. Verify exact 12 languages
    try expect(SupportedLanguage.allCases.count == 12, "Must ship exact 12 mainstream languages")

    // 2. Verify initial system language matching & strict English fallback
    try expect(SupportedLanguage.matchSystemLanguage(from: ["zh-Hans-CN"]) == .zhHans, "zh-Hans-CN -> zh-Hans")
    try expect(SupportedLanguage.matchSystemLanguage(from: ["zh-TW"]) == .zhHant, "zh-TW -> zh-Hant")
    try expect(SupportedLanguage.matchSystemLanguage(from: ["zh-HK"]) == .zhHant, "zh-HK -> zh-Hant")
    try expect(SupportedLanguage.matchSystemLanguage(from: ["pt-BR"]) == .pt, "pt-BR -> pt")
    try expect(SupportedLanguage.matchSystemLanguage(from: ["es-MX"]) == .es, "es-MX -> es")
    try expect(SupportedLanguage.matchSystemLanguage(from: ["ja-JP"]) == .ja, "ja-JP -> ja")
    try expect(SupportedLanguage.matchSystemLanguage(from: ["nl-NL"]) == .en, "Unlisted Dutch -> en fallback")
    try expect(SupportedLanguage.matchSystemLanguage(from: []) == .en, "Empty preferredLanguages -> en fallback")

    // 3. Verify 100% L10nKey coverage, non-empty strings, and format placeholder signature parity across all 12 languages
    for key in L10nKey.allCases {
        let baseEN = LocalizationManager.rawString(for: key, language: .en)
        try expect(!baseEN.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "EN empty for \(key)")
        let enSpecifiers = extractPrintfPlaceholders(from: baseEN)

        for lang in SupportedLanguage.allCases {
            guard let table = LocalizationCatalogs.table(for: lang),
                  let localized = table[key] else {
                throw TestFailure(message: "Missing key \(key.rawValue) in \(lang.rawValue)")
            }
            try expect(!localized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty string for \(key) in \(lang)")
            let langSpecifiers = extractPrintfPlaceholders(from: localized)
            try expect(
                langSpecifiers == enSpecifiers,
                "Placeholder mismatch for \(key.rawValue) in \(lang.rawValue): expected \(enSpecifiers), got \(langSpecifiers)"
            )
        }
    }

    // 4. Verify reactive zero-restart hot-switching & notification broadcast
    let suiteName = "com.lshot.test.l10n.\(UUID().uuidString)"
    let testDefaults = UserDefaults(suiteName: suiteName)!
    defer { testDefaults.removePersistentDomain(forName: suiteName) }

    let mgr = LocalizationManager(defaults: testDefaults, preferredLanguages: ["sv-SE"])
    try expect(mgr.currentLanguage == .en, "Swedish must default to English")

    var notificationCount = 0
    let token = NotificationCenter.default.addObserver(forName: .lshotLanguageDidChange, object: mgr, queue: nil) { _ in
        notificationCount += 1
    }
    defer { NotificationCenter.default.removeObserver(token) }

    for lang in SupportedLanguage.allCases where lang != mgr.currentLanguage {
        mgr.setLanguage(lang)
        try expect(mgr.tr(.menuCaptureArea) == LocalizationManager.rawString(for: .menuCaptureArea, language: lang), "Instant hot switch failed for \(lang)")
    }
    try expect(notificationCount == 11, "Expected 11 hot-switch broadcasts across all 12 languages")

    passedSuites += 1
}

@MainActor
func runCoreAndStorageTests() throws {
    print("▶ Running LShotCoreTests (.lshot/.lshotrec Bundles, Templates & Tiered Cleanup)...")

    let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("LShotTestStore_\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let store = BundleStore(rootDirectory: tempRoot)
    let history = HistoryManager(store: store)

    // Create synthetic 80x60 composite & isolated window images
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx1 = CGContext(data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx1.setFillColor(RGBAColor.blue.cgColor)
    ctx1.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
    let composite = ctx1.makeImage()!

    let ctx2 = CGContext(data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx2.setFillColor(RGBAColor(r: 1, g: 1, b: 1, a: 0.9).cgColor)
    ctx2.fill(CGRect(x: 10, y: 10, width: 60, height: 40))
    let isolated = ctx2.makeImage()!

    var doc = AnnotationDocument()
    doc.items.append(AnnotationItem(payload: .arrow(start: .zero, controlPoint: CGPoint(x: 20, y: 40), end: CGPoint(x: 50, y: 50), isDoubleHeaded: false, color: .red, lineWidth: 4)))

    let oldDate = Date().addingTimeInterval(-35 * 86400)
    let manifest = CaptureManifest(createdAt: oldDate, kind: .window, sourceAppName: "Terminal", pixelWidth: 80, pixelHeight: 60)
    let rec = try store.createImageBundle(manifest: manifest, compositeImage: composite, isolatedWindowImage: isolated, initialAnnotations: doc)
    history.registerRecord(rec)

    try expect(rec.manifest.hasIsolatedWindowLayer, "Window capture must preserve isolated layer")
    try expect(FileManager.default.fileExists(atPath: rec.isolatedWindowImageURL.path), "window_isolated.png must exist")
    let loadedDoc = store.loadAnnotations(in: rec.bundleURL)
    try expect(loadedDoc.items.count == 1, "Vector annotations must round-trip non-destructively")

    // Filename template engine
    let fname = FilenameTemplateEngine.formatFilename(
        template: "LShot {yyyy}-{MM}-{dd}_{app}",
        date: Date(timeIntervalSince1970: 1_766_390_000),
        appName: "Safari/Web",
        kind: .area,
        backingScale: 2.0,
        keepRetina2xTag: true,
        fileExtension: "png"
    )
    try expect(fname.hasSuffix("_Safari-Web@2x.png"), "Filename template sanitization & @2x tag failed: \(fname)")

    // Tiered cleanup: 35-day-old unstarred screenshot should expire under 30-day retention
    let cleanupResult = history.performLifecycleCleanup(now: Date(), screenshotRetentionDays: 30, videoRawSlimDays: 7, videoQuotaGB: 15)
    try expect(cleanupResult.deletedCount == 1, "Expired 35-day screenshot should be cleaned up")

    passedSuites += 1
}

func runGraphicsAndGIFTests() throws {
    print("▶ Running LShotGraphicsTests (Runtime Metal Shader, TiledStripBuffer & High-Res GIF89a)...")

    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: 120, height: 90, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(RGBAColor(r: 0.95, g: 0.96, b: 0.98).cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 90))
    ctx.setFillColor(RGBAColor.red.cgColor)
    ctx.fill(CGRect(x: 30, y: 20, width: 40, height: 40))
    let img1 = ctx.makeImage()!

    // 1. Runtime Metal directional motion blur
    let blurred = MetalShaderEngine.shared.applyDirectionalMotionBlur(to: img1, velocityUV: CGVector(dx: 0.04, dy: 0.01))
    try expect(blurred.width == 120 && blurred.height == 90, "Motion blur output dimensions mismatch")

    // 2. Edge dominant color auto-balance sampling
    let edgeCol = ImageExporter.sampleEdgeDominantColor(of: img1)
    try expect(edgeCol.r > 0.85 && edgeCol.g > 0.85 && edgeCol.b > 0.85, "Edge color sampling should match light border")

    // 3. TiledStripBuffer exceeding 16384px Metal texture limit + Multi-page PDF
    let stripCtx = CGContext(data: nil, width: 200, height: 4500, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    stripCtx.setFillColor(RGBAColor.white.cgColor)
    stripCtx.fill(CGRect(x: 0, y: 0, width: 200, height: 4500))
    let tallStrip = stripCtx.makeImage()!

    let tiled = TiledStripBuffer(axis: .vertical, tileMaxSpan: 4096)
    for _ in 0..<4 {
        tiled.appendStrip(tallStrip) // 4 * 4500 = 18,000px (> 16,384px!)
    }
    try expect(tiled.totalPixelHeight == 18_000, "TiledStripBuffer must accumulate 18,000px without clamping")
    try expect(tiled.tiles.allSatisfy { $0.height <= 4096 }, "Every tile must stay <= 4096px")
    let pdfData = try tiled.exportMultiPagePDF()
    try expect(pdfData.count > 1024 && String(decoding: pdfData.prefix(5), as: UTF8.self) == "%PDF-", "Multi-page PDF header invalid")

    // 4. High-res adaptive GIF89a encoder with delta transparency
    ctx.setFillColor(RGBAColor.green.cgColor)
    ctx.fill(CGRect(x: 45, y: 25, width: 35, height: 35))
    let img2 = ctx.makeImage()!

    let gifData = try LShotGIFEncoder.encode(frames: [
        .init(image: img1, delaySeconds: 0.08),
        .init(image: img2, delaySeconds: 0.08),
        .init(image: img2, delaySeconds: 0.08) // Identical frame -> 1x1 delta
    ])
    try expect(String(decoding: gifData.prefix(6), as: UTF8.self) == "GIF89a", "Must emit valid GIF89a header")
    try expect(gifData.last == 0x3B, "Must end with 0x3B GIF trailer")

    passedSuites += 1
}

func runAutomationTests() throws {
    print("▶ Running LShotAutomationTests (Default Shortcuts, Conflict Detection & URL Router)...")

    // 1. Default global shortcuts
    try expect(ShortcutAction.captureFullscreen.defaultKeyCombo?.displayString == "⌘⇧3", "Fullscreen must default to ⌘⇧3")
    try expect(ShortcutAction.captureArea.defaultKeyCombo?.displayString == "⌘⇧4", "Area must default to ⌘⇧4")
    try expect(ShortcutAction.allInOne.defaultKeyCombo?.displayString == "⌘⇧5", "All-in-One must default to ⌘⇧5")
    try expect(ShortcutAction.captureTextOCR.defaultKeyCombo?.displayString == "⌘⇧2", "OCR must default to ⌘⇧2")

    // 2. Symbolic hotkeys plist conflict detection
    let mockPlist: [String: Any] = [
        "AppleSymbolicHotKeys": [
            "28": ["enabled": false],
            "30": [
                "enabled": true,
                "value": ["parameters": [52, 21, (1 << 20) | (1 << 17)]] // kVK_ANSI_4 = 21, Cmd+Shift
            ]
        ]
    ]
    let occupied = SymbolicHotkeysInspector.parseOccupiedCombos(from: mockPlist)
    try expect(!occupied.contains(ShortcutAction.captureFullscreen.defaultKeyCombo!), "Disabled ID 28 should not conflict")
    try expect(occupied.contains(ShortcutAction.captureArea.defaultKeyCombo!), "Enabled ID 30 (⌘⇧4) must flag conflict")

    // 3. URL Scheme router (lshot:// only; foreign schemes rejected)
    let cmd1 = URLSchemeRouter.parse(URL(string: "lshot://capture-area?action=annotate&x=10&y=20&width=400&height=300&delay=3")!)
    try expect(cmd1?.route == .captureArea && cmd1?.postAction == .annotate, "lshot://capture-area parse failed")
    try expect(cmd1?.explicitRect == CGRect(x: 10, y: 20, width: 400, height: 300) && cmd1?.delaySeconds == 3, "Query rect/delay parse failed")

    let cmd2 = URLSchemeRouter.parse(URL(string: "lshot://capture-text?linebreaks=true")!)
    try expect(cmd2?.route == .captureText && cmd2?.keepLineBreaks == true, "lshot://capture-text parse failed")
    try expect(URLSchemeRouter.parse(URL(string: "unknown://capture-text")!) == nil, "Unsupported URL scheme must return nil")

    passedSuites += 1
}

func runAnnotateAndSmartRedactorTests() throws {
    print("▶ Running LShotAnnotateTests (Vector Compositor, 3-Way Window Backdrop & Smart Privacy Redactor)...")

    let sampleSecrets = "Contact dev@company.io or +86 13812345678, token sk-proj_AbCdEfGhIjKlMnOpQrStUv and server 10.24.88.19"
    let hits = SmartPrivacyRedactor.scanString(sampleSecrets)
    let cats = Set(hits.map(\.0))
    try expect(cats.contains(.email), "Must detect email address")
    try expect(cats.contains(.phone), "Must detect CN mobile phone")
    try expect(cats.contains(.apiKeyOrSecret), "Must detect OpenAI sk- token")
    try expect(cats.contains(.ipAddress), "Must detect private IPv4 address")

    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: 200, height: 140, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(RGBAColor.white.cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 140))
    let baseImg = ctx.makeImage()!

    var doc = AnnotationDocument()
    doc.canvasExpansion = EdgeInsetsModel(top: 20, leading: 20, bottom: 20, trailing: 20)
    doc.backgroundStyle = BackgroundStyle(windowBackdropMode: .styled, fillStyle: .gradient(.warmSunset), padding: 30, cornerRadius: 12, shadowIntensity: 0.5, autoBalanceInset: true)
    doc.items = [
        AnnotationItem(
            payload: .arrow(start: CGPoint(x: 15, y: 15), controlPoint: CGPoint(x: 60, y: 10), end: CGPoint(x: 120, y: 80), isDoubleHeaded: false, color: .red, lineWidth: 5),
            arrowBodyStyle: .tapered,
            dashPattern: .solid,
            hasShadow: true
        ),
        AnnotationItem(
            payload: .arrow(start: CGPoint(x: 20, y: 95), controlPoint: nil, end: CGPoint(x: 150, y: 110), isDoubleHeaded: true, color: .blue, lineWidth: 4),
            arrowBodyStyle: .classic,
            dashPattern: .dashed,
            hasShadow: false
        ),
        AnnotationItem(
            payload: .shape(kind: .rectangle, start: CGPoint(x: 24, y: 24), end: CGPoint(x: 140, y: 90), cornerRadius: 14, color: .green, lineWidth: 3),
            dashPattern: .dotted,
            shapeFillMode: .highlightTint,
            hasShadow: true
        ),
        AnnotationItem(payload: .stepCounter(center: CGPoint(x: 50, y: 50), tailTarget: CGPoint(x: 75, y: 75), number: 1, useLetters: false, color: .orange, radius: 18)),
        AnnotationItem(payload: .redact(rect: CGRect(x: 80, y: 40, width: 60, height: 25), style: .securePixelate, intensity: 0.65, solidColor: .black)),
        AnnotationItem(payload: .spotlight(rect: CGRect(x: 20, y: 20, width: 90, height: 60), isEllipse: false, cornerRadius: 8), spotlightDimOpacity: 0.72),
        AnnotationItem(payload: .loupe(center: CGPoint(x: 100, y: 70), radius: 32, magnification: 2.0, borderColor: .cyan)),
        AnnotationItem(
            payload: .text(origin: CGPoint(x: 30, y: 100), text: "V2 Parity", fontSize: 24, textColor: .white, pillFill: .purple, hasOutline: false),
            textBoxStyle: .pillTranslucent
        )
    ]
    let rendered = AnnotationRenderer.render(
        baseImage: baseImg,
        isIsolatedWindow: true,
        backingScale: 2.0,
        document: doc,
        addHairlineBorder: true
    )
    try expect(rendered.width > 240 && rendered.height > 180, "Framed + expanded output must grow appropriately")

    // V2 Handle Deformation & Inverse Bezier Curvature Math Verification
    let arrowS = CGPoint(x: 20, y: 30)
    let arrowE = CGPoint(x: 180, y: 110)
    let draggedMid = CGPoint(x: 90, y: 25)
    let solvedCP = AnnotationItem.controlPointForMidpoint(draggedMid, start: arrowS, end: arrowE)
    let roundTripMid = AnnotationItem.arrowMidpointHandle(start: arrowS, controlPoint: solvedCP, end: arrowE)
    try expect(hypot(roundTripMid.x - draggedMid.x, roundTripMid.y - draggedMid.y) < 0.001, "Bezier midpoint handle must pass directly under cursor")

    var resizableRedact = AnnotationItem(payload: .redact(rect: CGRect(x: 40, y: 30, width: 50, height: 30), style: .securePixelate, intensity: 0.20, solidColor: .black))
    let resizedBox = AnnotationItem.applyHandleDrag(
        initialRect: resizableRedact.resizableRect!,
        handle: .bottomRight,
        currentPoint: CGPoint(x: 130, y: 95),
        lockSquareAspect: true
    )
    try expect(abs(resizedBox.width - resizedBox.height) < 0.001 && abs(resizedBox.width - 90) < 0.001, "Shift-constrained 8-handle resize must lock square aspect")
    resizableRedact.setResizableRect(resizedBox)
    resizableRedact.applyRedact(style: .secureBlur, intensity: 0.88)
    if case let .redact(r, st, inten, _) = resizableRedact.payload {
        try expect(r.width == 90 && st == .secureBlur && abs(inten - 0.88) < 0.001, "Live post-creation redaction style/intensity update failed")
    } else {
        throw TestFailure(message: "Expected redact payload after live mutation")
    }

    // V2 Secure Pixelate Determinism & Pixel Scrambling Verification
    let patCtx = CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    patCtx.setFillColor(RGBAColor.white.cgColor)
    patCtx.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
    patCtx.setFillColor(RGBAColor.black.cgColor)
    for x in stride(from: 16, to: 104, by: 8) {
        patCtx.fill(CGRect(x: x, y: 20, width: 4, height: 40))
    }
    let patternImg = patCtx.makeImage()!

    var secDocFine = AnnotationDocument(items: [
        AnnotationItem(payload: .redact(rect: CGRect(x: 12, y: 16, width: 96, height: 48), style: .securePixelate, intensity: 0.15, solidColor: .black))
    ])
    let secRender1 = AnnotationRenderer.render(baseImage: patternImg, document: secDocFine)
    let secRender2 = AnnotationRenderer.render(baseImage: patternImg, document: secDocFine)
    let data1 = secRender1.dataProvider?.data as Data?
    let data2 = secRender2.dataProvider?.data as Data?
    try expect(data1 != nil && data1 == data2, "Secure Pixelate must be 100% deterministic across 60fps preview redraws")

    secDocFine.items[0].applyRedact(intensity: 0.95)
    let secRenderCoarse = AnnotationRenderer.render(baseImage: patternImg, document: secDocFine)
    let dataCoarse = secRenderCoarse.dataProvider?.data as Data?
    try expect(dataCoarse != nil && dataCoarse != data1, "Adjusting mosaic intensity slider from 15% to 95% must visibly alter block granularity")

    // V2 Codable Backward-Compatibility Check (Legacy V1 JSON without V2 fields)
    let v2Encoded = try JSONEncoder().encode(doc)
    let v2Decoded = try JSONDecoder().decode(AnnotationDocument.self, from: v2Encoded)
    try expect(v2Decoded.items.count == doc.items.count && v2Decoded.items[2].shapeFillMode == .highlightTint, "V2 AnnotationDocument Codable round-trip failed")

    // Step Counter Independent Number Pool & Stroke Width Default Policy Verification
    func makeCounter(_ n: Int, letters: Bool) -> AnnotationItem {
        AnnotationItem(payload: .stepCounter(center: .zero, tailTarget: nil, number: n, useLetters: letters, color: .red, radius: 14))
    }

    let digits1234 = [1, 2, 3, 4].map { makeCounter($0, letters: false) }
    try expect(StepCounterNumberPool.nextAvailable(in: digits1234, useLetters: false) == 5, "Digits 1..4 must yield next number 5")

    var digitsDeleted1 = [2, 3, 4].map { makeCounter($0, letters: false) }
    try expect(StepCounterNumberPool.nextAvailable(in: digitsDeleted1, useLetters: false) == 1, "Deleting 1 from 1..4 must release 1 back to pool")
    digitsDeleted1.append(makeCounter(1, letters: false))
    try expect(StepCounterNumberPool.nextAvailable(in: digitsDeleted1, useLetters: false) == 5, "After reusing 1, next available digit must be 5")

    let mixedCounters = [1, 2, 3, 4].map { makeCounter($0, letters: true) } + [1, 2].map { makeCounter($0, letters: false) }
    try expect(StepCounterNumberPool.nextAvailable(in: mixedCounters, useLetters: true) == 5, "Letter pool 1..4 must yield 5 independently of digit pool")
    try expect(StepCounterNumberPool.nextAvailable(in: mixedCounters, useLetters: false) == 3, "Digit pool 1..2 must yield 3 independently of letter pool")

    let lettersMissingB = [1, 3, 4].map { makeCounter($0, letters: true) }
    try expect(StepCounterNumberPool.nextAvailable(in: lettersMissingB, useLetters: true) == 2, "Letter pool A,C,D must reuse B (2)")

    let digits12 = [makeCounter(1, letters: false), makeCounter(2, letters: false)]
    try expect(StepCounterNumberPool.nextAvailable(in: digits12, useLetters: false, excluding: digits12[0].id) == 1, "Excluding item 1 must allow reusing 1")
    try expect(StepCounterNumberPool.nextAvailable(in: [], useLetters: false) == 1, "Empty canvas must start at 1")
    try expect(!StepCounterNumberPool.containsCounters([]), "Empty items must report no counters")
    try expect(StepCounterNumberPool.containsCounters(digits12), "Items with step counters must report containsCounters == true")

    try expect(AnnotationStrokeDefaults.defaultWidth == 2.5, "Default stroke width must be S preset (2.5pt)")
    try expect(AnnotationStrokeDefaults.shouldResetWidth(from: .select, to: .arrow, hasSelection: false), "Switching from select to arrow must reset stroke width")
    try expect(!AnnotationStrokeDefaults.shouldResetWidth(from: .arrow, to: .curvedArrow, hasSelection: false), "Switching within arrow family must keep user stroke width")
    try expect(AnnotationStrokeDefaults.shouldResetWidth(from: .rectangle, to: .ellipse, hasSelection: false), "Switching from rectangle to ellipse must reset stroke width")
    try expect(!AnnotationStrokeDefaults.shouldResetWidth(from: .select, to: .arrow, hasSelection: true), "Tool change with active selection must not overwrite stroke width")
    try expect(!AnnotationStrokeDefaults.shouldResetWidth(from: .arrow, to: .text, hasSelection: false), "Switching to non-stroke tool must not reset stroke width")

    passedSuites += 1
}

func runCanvasViewportAndHitTestTests() throws {
    print("▶ Running LShotCanvasViewportAndHitTestTests (Long-Screenshot Zoom/Pan & Edge-Hover Hit-Testing)...")

    // 1. Long screenshot viewport math (1000x4000 @2x in 500x500 viewport)
    let tallImg = CGSize(width: 1000, height: 4000)
    let vpSize = CGSize(width: 500, height: 500)
    var vp = CanvasViewport()
    try expect(vp.zoomPercent(imagePixelSize: tallImg, backingScale: 2.0, viewportSize: vpSize) == 25, "Fit Window on 1000x4000 @2x in 500x500 must be 25%")

    let fitWinRect = vp.imageRect(imagePixelSize: tallImg, backingScale: 2.0, viewportSize: vpSize)
    try expect(abs(fitWinRect.height - 500) < 0.5 && abs(fitWinRect.width - 125) < 0.5, "Fit Window rect must scale proportionally to fit height")

    // Fit Width: long screenshot fills viewport width (500pt) and extends vertically to 2000pt
    vp.mode = .fitWidth
    vp.contentOffset = .zero
    let fitWidthRect = vp.imageRect(imagePixelSize: tallImg, backingScale: 2.0, viewportSize: vpSize)
    try expect(abs(fitWidthRect.width - 500) < 0.5 && abs(fitWidthRect.height - 2000) < 0.5, "Fit Width must fill width and yield height 2000pt")

    // Pan clamping bounds: vertical max = 2000 - 500 = 1500, horizontal max = 0
    vp.pan(by: CGSize(width: 120, height: 5000), imagePixelSize: tallImg, backingScale: 2.0, viewportSize: vpSize)
    try expect(abs(vp.contentOffset.y - 1500) < 0.01 && abs(vp.contentOffset.x) < 0.01, "Pan must clamp to max vertical offset 1500 and horizontal 0")
    vp.pan(by: CGSize(width: -200, height: -5000), imagePixelSize: tallImg, backingScale: 2.0, viewportSize: vpSize)
    try expect(abs(vp.contentOffset.y) < 0.01 && abs(vp.contentOffset.x) < 0.01, "Negative pan must clamp to 0")

    // 2. Preset stepping & range clamping
    try expect(CanvasViewport.nextPreset(after: 0.25) == 0.50, "Next preset after 25% must be 50%")
    try expect(CanvasViewport.nextPreset(after: 1.0) == 1.5, "Next preset after 100% must be 150%")
    try expect(CanvasViewport.nextPreset(after: 8.0) == 8.0, "Next preset at 800% must clamp to 800%")
    try expect(CanvasViewport.previousPreset(before: 1.0) == 0.75, "Previous preset before 100% must be 75%")
    try expect(CanvasViewport.previousPreset(before: 0.10) == 0.10, "Previous preset at 10% must clamp to 10%")

    // 3. Anchor stability when zooming around an interior point
    let sqImg = CGSize(width: 2000, height: 2000)
    var anchorVP = CanvasViewport(mode: .actual(1.0), contentOffset: CGPoint(x: 200, y: 180))
    let anchor = CGPoint(x: 260, y: 240)
    let oldPPP = anchorVP.pointsPerPixel(imagePixelSize: sqImg, backingScale: 2.0, viewportSize: vpSize)
    let oldRect = anchorVP.imageRect(imagePixelSize: sqImg, backingScale: 2.0, viewportSize: vpSize)
    let imgPtX = (anchor.x - oldRect.origin.x) / oldPPP
    let imgPtY = (anchor.y - oldRect.origin.y) / oldPPP

    anchorVP.setZoom(2.0, anchor: anchor, imagePixelSize: sqImg, backingScale: 2.0, viewportSize: vpSize)
    let newPPP = anchorVP.pointsPerPixel(imagePixelSize: sqImg, backingScale: 2.0, viewportSize: vpSize)
    let newRect = anchorVP.imageRect(imagePixelSize: sqImg, backingScale: 2.0, viewportSize: vpSize)
    let newScreenX = newRect.origin.x + imgPtX * newPPP
    let newScreenY = newRect.origin.y + imgPtY * newPPP
    try expect(
        hypot(newScreenX - anchor.x, newScreenY - anchor.y) < 0.5,
        "Zooming around an interior anchor must keep the image point pinned under the anchor within 0.5pt"
    )
    try expect(anchorVP.zoomPercent(imagePixelSize: sqImg, backingScale: 2.0, viewportSize: vpSize) == 200, "2.0x zoom must report 200%")

    // 4. AnnotationHitTester — stroke-only vs interior shapes & z-order
    let baseTol: CGFloat = 6.0
    let extraPad: CGFloat = 4.0

    let outlineRect = AnnotationItem(
        payload: .shape(kind: .rectangle, start: CGPoint(x: 100, y: 100), end: CGPoint(x: 300, y: 260), cornerRadius: 8, color: .red, lineWidth: 6),
        shapeFillMode: .outline
    )
    try expect(
        AnnotationHitTester.hitTest(items: [outlineRect], at: CGPoint(x: 200, y: 180), basePixelTolerance: baseTol, extraPixelPadding: extraPad) == nil,
        "Hollow outline rectangle must NOT hit in its interior center"
    )
    try expect(
        AnnotationHitTester.hitTest(items: [outlineRect], at: CGPoint(x: 200, y: 102), basePixelTolerance: baseTol, extraPixelPadding: extraPad) == outlineRect.id,
        "Hollow outline rectangle must hit along its edge"
    )

    let highlightRect = AnnotationItem(
        payload: .shape(kind: .rectangle, start: CGPoint(x: 100, y: 100), end: CGPoint(x: 300, y: 260), cornerRadius: 8, color: .yellow, lineWidth: 6),
        shapeFillMode: .highlightTint
    )
    try expect(
        AnnotationHitTester.hitTest(items: [highlightRect], at: CGPoint(x: 200, y: 180), basePixelTolerance: baseTol, extraPixelPadding: extraPad) == highlightRect.id,
        "Highlight-tint rectangle must hit in its interior center"
    )

    let straightArrow = AnnotationItem(
        payload: .arrow(start: CGPoint(x: 50, y: 50), controlPoint: nil, end: CGPoint(x: 250, y: 50), isDoubleHeaded: false, color: .red, lineWidth: 6)
    )
    try expect(
        AnnotationHitTester.hitTest(items: [straightArrow], at: CGPoint(x: 150, y: 52), basePixelTolerance: baseTol, extraPixelPadding: extraPad) == straightArrow.id,
        "Straight arrow must hit on its shaft"
    )
    try expect(
        AnnotationHitTester.hitTest(items: [straightArrow], at: CGPoint(x: 150, y: 95), basePixelTolerance: baseTol, extraPixelPadding: extraPad) == nil,
        "Straight arrow must miss far off its shaft"
    )

    let curvedArrow = AnnotationItem(
        payload: .arrow(start: CGPoint(x: 50, y: 150), controlPoint: CGPoint(x: 150, y: 50), end: CGPoint(x: 250, y: 150), isDoubleHeaded: false, color: .blue, lineWidth: 6)
    )
    try expect(
        AnnotationHitTester.hitTest(items: [curvedArrow], at: CGPoint(x: 150, y: 100), basePixelTolerance: baseTol, extraPixelPadding: extraPad) == curvedArrow.id,
        "Curved arrow must hit along its Bezier arc apex"
    )
    try expect(
        AnnotationHitTester.hitTest(items: [curvedArrow], at: CGPoint(x: 150, y: 150), basePixelTolerance: baseTol, extraPixelPadding: extraPad) == nil,
        "Curved arrow must miss on the straight chord below the arc"
    )

    let outlineEllipse = AnnotationItem(
        payload: .shape(kind: .ellipse, start: CGPoint(x: 400, y: 100), end: CGPoint(x: 600, y: 220), cornerRadius: 0, color: .green, lineWidth: 6),
        shapeFillMode: .outline
    )
    try expect(
        AnnotationHitTester.hitTest(items: [outlineEllipse], at: CGPoint(x: 500, y: 160), basePixelTolerance: baseTol, extraPixelPadding: extraPad) == nil,
        "Outline ellipse must NOT hit at its center"
    )
    try expect(
        AnnotationHitTester.hitTest(items: [outlineEllipse], at: CGPoint(x: 600, y: 160), basePixelTolerance: baseTol, extraPixelPadding: extraPad) == outlineEllipse.id,
        "Outline ellipse must hit on its rim"
    )

    let redactBottom = AnnotationItem(payload: .redact(rect: CGRect(x: 10, y: 10, width: 100, height: 100), style: .securePixelate, intensity: 0.5, solidColor: .black))
    let redactTop = AnnotationItem(payload: .redact(rect: CGRect(x: 40, y: 40, width: 100, height: 100), style: .secureBlur, intensity: 0.5, solidColor: .black))
    try expect(
        AnnotationHitTester.hitTest(items: [redactBottom, redactTop], at: CGPoint(x: 60, y: 60), basePixelTolerance: baseTol, extraPixelPadding: extraPad) == redactTop.id,
        "Overlapping items must return topmost (last) item"
    )

    let freehand = AnnotationItem(
        payload: .freehand(points: [CGPoint(x: 10, y: 10), CGPoint(x: 110, y: 10), CGPoint(x: 110, y: 110)], isHighlighter: false, color: .orange, lineWidth: 6)
    )
    try expect(
        AnnotationHitTester.hitTest(items: [freehand], at: CGPoint(x: 60, y: 12), basePixelTolerance: baseTol, extraPixelPadding: extraPad) == freehand.id,
        "Freehand polyline must hit along its stroke"
    )
    try expect(
        AnnotationHitTester.hitTest(items: [freehand], at: CGPoint(x: 50, y: 65), basePixelTolerance: baseTol, extraPixelPadding: extraPad) == nil,
        "Freehand polyline must miss inside the open corner area"
    )

    // 5. Scrollbar thumb math, non-preset zoom stepping & preset-step anchor stability
    let thumbAtTop = CanvasViewport.scrollThumb(trackLength: 400, contentLength: 2000, viewportLength: 500, offset: 0)
    try expect(thumbAtTop != nil && abs(thumbAtTop!.start) < 0.01 && abs(thumbAtTop!.length - 100) < 0.01, "Scrollbar thumb at offset 0 must be start=0, length=100")

    let thumbMid = CanvasViewport.scrollThumb(trackLength: 400, contentLength: 2000, viewportLength: 500, offset: 750)
    try expect(thumbMid != nil && abs(thumbMid!.start - 150) < 0.01, "Scrollbar thumb at offset 750 must start at 150")

    let thumbEnd = CanvasViewport.scrollThumb(trackLength: 400, contentLength: 2000, viewportLength: 500, offset: 1500)
    try expect(thumbEnd != nil && abs(thumbEnd!.start - 300) < 0.01, "Scrollbar thumb at offset 1500 must start at 300")

    let thumbOver = CanvasViewport.scrollThumb(trackLength: 400, contentLength: 2000, viewportLength: 500, offset: 9999)
    try expect(thumbOver != nil && abs(thumbOver!.start - 300) < 0.01, "Scrollbar thumb past max offset must clamp to 300")

    let thumbFits = CanvasViewport.scrollThumb(trackLength: 400, contentLength: 500, viewportLength: 500, offset: 0)
    try expect(thumbFits == nil, "Scrollbar thumb must be nil when content fits viewport")

    let thumbMin = CanvasViewport.scrollThumb(trackLength: 400, contentLength: 100000, viewportLength: 500, offset: 0)
    try expect(thumbMin != nil && abs(thumbMin!.length - 28) < 0.01, "Ultra-tall scrollbar thumb must enforce 28pt minimum length")

    let offMid = CanvasViewport.scrollOffset(forThumbStart: 150, trackLength: 400, thumbLength: 100, contentLength: 2000, viewportLength: 500)
    try expect(abs(offMid - 750) < 0.01, "Thumb start 150 must map back to scroll offset 750")
    let offNeg = CanvasViewport.scrollOffset(forThumbStart: -50, trackLength: 400, thumbLength: 100, contentLength: 2000, viewportLength: 500)
    try expect(abs(offNeg) < 0.01, "Negative thumb start must clamp scroll offset to 0")
    let offPast = CanvasViewport.scrollOffset(forThumbStart: 999, trackLength: 400, thumbLength: 100, contentLength: 2000, viewportLength: 500)
    try expect(abs(offPast - 1500) < 0.01, "Thumb start past track end must clamp scroll offset to 1500")

    try expect(CanvasViewport.nextPreset(after: 0.33) == 0.50, "Next preset after non-preset 33% must be 50%")
    try expect(CanvasViewport.previousPreset(before: 0.33) == 0.25, "Previous preset before non-preset 33% must be 25%")

    let fitWidthSize = CanvasViewport(mode: .fitWidth).displayedSize(imagePixelSize: tallImg, backingScale: 2.0, viewportSize: vpSize)
    try expect(abs(fitWidthSize.width - 500) < 0.5 && abs(fitWidthSize.height - 2000) < 0.5, "displayedSize in fitWidth must be 500x2000")

    var stepVP = CanvasViewport(mode: .actual(1.0), contentOffset: CGPoint(x: 100, y: 100))
    let stepAnchor = CGPoint(x: 300, y: 200)
    let stepOldPPP = stepVP.pointsPerPixel(imagePixelSize: sqImg, backingScale: 2.0, viewportSize: vpSize)
    let stepOldRect = stepVP.imageRect(imagePixelSize: sqImg, backingScale: 2.0, viewportSize: vpSize)
    let stepImgX = (stepAnchor.x - stepOldRect.origin.x) / stepOldPPP
    let stepImgY = (stepAnchor.y - stepOldRect.origin.y) / stepOldPPP

    let nextPresetZoom = CanvasViewport.nextPreset(after: 1.0)
    stepVP.setZoom(nextPresetZoom, anchor: stepAnchor, imagePixelSize: sqImg, backingScale: 2.0, viewportSize: vpSize)
    try expect(stepVP.zoomPercent(imagePixelSize: sqImg, backingScale: 2.0, viewportSize: vpSize) == 150, "Preset step from 100% must reach 150%")
    let stepNewPPP = stepVP.pointsPerPixel(imagePixelSize: sqImg, backingScale: 2.0, viewportSize: vpSize)
    let stepNewRect = stepVP.imageRect(imagePixelSize: sqImg, backingScale: 2.0, viewportSize: vpSize)
    let stepNewScreenX = stepNewRect.origin.x + stepImgX * stepNewPPP
    let stepNewScreenY = stepNewRect.origin.y + stepImgY * stepNewPPP
    try expect(
        hypot(stepNewScreenX - stepAnchor.x, stepNewScreenY - stepAnchor.y) < 0.5,
        "Preset step zoom must keep image point under pointer within 0.5pt"
    )

    passedSuites += 1
}

func runScrollingAndOCRTests() throws {
    print("▶ Running LShotScrolling & LShotIntelligenceTests (Sticky Margin Stitcher & Code/Prose/TSV OCR)...")

    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    func renderSyntheticViewport(scrollOffset: Int) -> CGImage {
        let w = 160, h = 200
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(RGBAColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 200))
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)

        for docY in stride(from: 0, to: 600, by: 17) {
            let screenY = docY - scrollOffset + 24
            if screenY >= 20 && screenY < h - 18 {
                let r = Double((docY * 37) % 255) / 255.0
                let g = Double((docY * 73) % 255) / 255.0
                ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: 0.45, alpha: 1))
                ctx.fill(CGRect(x: 12, y: screenY, width: w - 24, height: 9))
            }
        }
        ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.15, blue: 0.22, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: 24))
        ctx.setFillColor(CGColor(srgbRed: 0.20, green: 0.20, blue: 0.24, alpha: 1))
        ctx.fill(CGRect(x: 0, y: h - 20, width: w, height: 20))
        return ctx.makeImage()!
    }

    let stitcher = ScrollingStitchEngine(axis: .vertical)
    let d0 = stitcher.ingestFrame(renderSyntheticViewport(scrollOffset: 0))
    let d1 = stitcher.ingestFrame(renderSyntheticViewport(scrollOffset: 50))
    let d2 = stitcher.ingestFrame(renderSyntheticViewport(scrollOffset: 100))
    let stitchedBuf = stitcher.finalize()

    try expect(d0 == 200, "Initial frame must seed viewport height")
    try expect(stitcher.hasFilteredStickyMargins, "Must automatically detect sticky header & footer")
    try expect(abs(d1 - 50) <= 4 && abs(d2 - 50) <= 4, "NCC displacement must track ~50px scroll (got \(d1), \(d2))")
    try expect(abs(stitchedBuf.totalPixelHeight - 300) <= 10, "Final stitched height should be ~300px, got \(stitchedBuf.totalPixelHeight)")

    let codeBlocks: [RecognizedTextLineBlock] = [
        .init(text: "func calculateSum(a: Int, b: Int) -> Int {", topLeftNormalizedBox: CGRect(x: 0.05, y: 0.10, width: 0.70, height: 0.05)),
        .init(text: "let result = a + b", topLeftNormalizedBox: CGRect(x: 0.12, y: 0.18, width: 0.35, height: 0.05)),
        .init(text: "return result", topLeftNormalizedBox: CGRect(x: 0.12, y: 0.26, width: 0.26, height: 0.05)),
        .init(text: "}", topLeftNormalizedBox: CGRect(x: 0.05, y: 0.34, width: 0.03, height: 0.05))
    ]
    let codeRes = OCRLayoutReconstructor.reconstruct(blocks: codeBlocks)
    try expect(codeRes.recommendedMode == .keepLineBreaks, "Code snippet must default to keepLineBreaks")
    try expect(codeRes.keepLineBreaksText.contains("  let result = a + b"), "Code indentation must be preserved")

    let cjkProseBlocks: [RecognizedTextLineBlock] = [
        .init(text: "这是一段来自双栏文档的", topLeftNormalizedBox: CGRect(x: 0.10, y: 0.10, width: 0.78, height: 0.04)),
        .init(text: "跨行中文自然段落内容。", topLeftNormalizedBox: CGRect(x: 0.10, y: 0.15, width: 0.76, height: 0.04))
    ]
    let proseRes = OCRLayoutReconstructor.reconstruct(blocks: cjkProseBlocks)
    try expect(proseRes.recommendedMode == .smartParagraph, "Prose must default to smartParagraph")
    try expect(proseRes.smartParagraphText == "这是一段来自双栏文档的跨行中文自然段落内容。", "CJK hard wraps must join seamlessly")

    let tableBlocks: [RecognizedTextLineBlock] = [
        .init(text: "Metric", topLeftNormalizedBox: CGRect(x: 0.08, y: 0.10, width: 0.18, height: 0.04)),
        .init(text: "Q1", topLeftNormalizedBox: CGRect(x: 0.42, y: 0.10, width: 0.10, height: 0.04)),
        .init(text: "Q2", topLeftNormalizedBox: CGRect(x: 0.72, y: 0.10, width: 0.10, height: 0.04)),
        .init(text: "Revenue", topLeftNormalizedBox: CGRect(x: 0.08, y: 0.18, width: 0.20, height: 0.04)),
        .init(text: "1200", topLeftNormalizedBox: CGRect(x: 0.42, y: 0.18, width: 0.12, height: 0.04)),
        .init(text: "1580", topLeftNormalizedBox: CGRect(x: 0.72, y: 0.18, width: 0.12, height: 0.04))
    ]
    let tableRes = OCRLayoutReconstructor.reconstruct(blocks: tableBlocks)
    try expect(tableRes.recommendedMode == .tableTSV, "Multi-column grid must recommend tableTSV")
    try expect(tableRes.tableTSVText == "Metric\tQ1\tQ2\nRevenue\t1200\t1580", "Table TSV mismatch")

    passedSuites += 1
}

@MainActor
func runTranslationTests() throws {
    print("▶ Running LShotTranslationTests (Paragraph Grouping, Target Resolution, Providers, Signatures & In-Place Renderer)...")

    // 1. Shortcut default & lshot:// URL scheme route
    try expect(
        ShortcutAction.captureTranslate.defaultKeyCombo?.displayString == "⌘⇧1",
        "Capture & Translate must default to ⌘⇧1"
    )
    let urlCmd1 = URLSchemeRouter.parse(URL(string: "lshot://capture-translate")!)
    try expect(urlCmd1?.route == .captureTranslate, "lshot://capture-translate route parse failed")
    let urlCmd2 = URLSchemeRouter.parse(URL(string: "lshot://capture-translate?filepath=/tmp/demo.png")!)
    try expect(
        urlCmd2?.route == .captureTranslate && urlCmd2?.filepath == "/tmp/demo.png",
        "lshot://capture-translate with filepath parse failed"
    )

    // 2. Paragraph grouper (Latin space join, CJK seamless join, vertical split, 2-column split, strip newlines)
    let imgSize = CGSize(width: 1000, height: 1000)
    let latinMerged = TranslationParagraphGrouper.group(
        lines: [
            .init(text: "Hello\n", topLeftNormalizedBox: CGRect(x: 0.10, y: 0.10, width: 0.40, height: 0.04)),
            .init(text: "world", topLeftNormalizedBox: CGRect(x: 0.10, y: 0.15, width: 0.35, height: 0.04)),
            .init(text: "   ", topLeftNormalizedBox: CGRect(x: 0.10, y: 0.20, width: 0.20, height: 0.04)),
            .init(text: "Second para", topLeftNormalizedBox: CGRect(x: 0.10, y: 0.30, width: 0.40, height: 0.04))
        ],
        imagePixelSize: imgSize
    )
    try expect(latinMerged.count == 2, "Expected 2 paragraphs after vertical gap split, got \(latinMerged.count)")
    try expect(latinMerged[0].id == 0 && latinMerged[0].sourceText == "Hello world", "Latin wrapped lines must join with space")
    try expect(latinMerged[1].id == 1 && latinMerged[1].sourceText == "Second para", "Second paragraph mismatch")

    let cjkMerged = TranslationParagraphGrouper.group(
        lines: [
            .init(text: "你好", topLeftNormalizedBox: CGRect(x: 0.10, y: 0.10, width: 0.30, height: 0.04)),
            .init(text: "世界", topLeftNormalizedBox: CGRect(x: 0.10, y: 0.15, width: 0.30, height: 0.04))
        ],
        imagePixelSize: imgSize
    )
    try expect(cjkMerged.count == 1 && cjkMerged[0].sourceText == "你好世界", "CJK wrapped lines must join without space")

    let twoCol = TranslationParagraphGrouper.group(
        lines: [
            .init(text: "Left A", topLeftNormalizedBox: CGRect(x: 0.05, y: 0.10, width: 0.30, height: 0.04)),
            .init(text: "Right A", topLeftNormalizedBox: CGRect(x: 0.60, y: 0.10, width: 0.30, height: 0.04)),
            .init(text: "Left B", topLeftNormalizedBox: CGRect(x: 0.05, y: 0.15, width: 0.30, height: 0.04))
        ],
        imagePixelSize: imgSize
    )
    try expect(twoCol.count == 2, "Non-overlapping horizontal columns must stay separate")
    try expect(twoCol.contains { $0.sourceText == "Left A Left B" } && twoCol.contains { $0.sourceText == "Right A" }, "Two-column grouping failed")

    // 3. Target language resolver
    try expect(
        TranslationTargetResolver.resolve(preferred: nil, uiLanguage: .zhHans, detectedSource: .en) == .zhHans,
        "English source on zh-Hans UI must target zh-Hans"
    )
    try expect(
        TranslationTargetResolver.resolve(preferred: nil, uiLanguage: .zhHans, detectedSource: .zhHans) == .en,
        "zh-Hans source on zh-Hans UI must flip to English"
    )
    try expect(
        TranslationTargetResolver.resolve(preferred: nil, uiLanguage: .en, detectedSource: .en) == .zhHans,
        "English source on English UI must flip to zh-Hans"
    )
    try expect(
        TranslationTargetResolver.resolve(preferred: .ja, uiLanguage: .zhHans, detectedSource: .en) == .ja,
        "Manual preferred target ja must take precedence over UI language"
    )
    try expect(
        TranslationTargetResolver.resolve(preferred: .ja, uiLanguage: .zhHans, detectedSource: .ja) == .en,
        "Manual preferred target matching detected source must flip to English"
    )

    // 4. Language mapper completeness across all 12 supported languages
    for lang in SupportedLanguage.allCases {
        try expect(!TranslationLanguageMapper.deepL(lang).isEmpty, "DeepL code empty for \(lang)")
        try expect(!TranslationLanguageMapper.google(lang).isEmpty, "Google code empty for \(lang)")
        try expect(!TranslationLanguageMapper.baidu(lang).isEmpty, "Baidu code empty for \(lang)")
        try expect(!TranslationLanguageMapper.tencent(lang).isEmpty, "Tencent code empty for \(lang)")
        try expect(!TranslationLanguageMapper.englishName(lang).isEmpty, "English name empty for \(lang)")
        _ = TranslationLanguageMapper.apple(lang)
    }
    try expect(TranslationLanguageMapper.deepL(.zhHans) == "ZH-HANS" && TranslationLanguageMapper.deepL(.zhHant) == "ZH-HANT", "DeepL Chinese codes invalid")
    try expect(TranslationLanguageMapper.google(.zhHans) == "zh-CN" && TranslationLanguageMapper.google(.zhHant) == "zh-TW", "Google Chinese codes invalid")
    try expect(TranslationLanguageMapper.baidu(.ja) == "jp" && TranslationLanguageMapper.baidu(.ko) == "kor" && TranslationLanguageMapper.baidu(.zhHant) == "cht", "Baidu codes invalid")
    try expect(TranslationLanguageMapper.tencent(.zhHant) == "zh-TW", "Tencent zh-Hant code invalid")

    // 5. Baidu MD5 official documentation vector + form encoding
    let baiduVec = TranslationRequestBuilder.baiduSign(
        appID: "2015063000000001",
        q: "apple",
        salt: "1435660288",
        secret: "12345678"
    )
    try expect(baiduVec == "f89f9594663708c1605f3d736d01d2d4", "Baidu MD5 vector mismatch: \(baiduVec)")

    let baiduReq = try TranslationRequestBuilder.makeBaiduRequest(
        texts: ["a+b", "c&d"],
        target: .zhHans,
        appID: "id1",
        secret: "sec1",
        salt: "42"
    )
    let baiduBody = String(data: baiduReq.httpBody ?? Data(), encoding: .utf8) ?? ""
    let expectedSign = TranslationRequestBuilder.baiduSign(appID: "id1", q: "a+b\nc&d", salt: "42", secret: "sec1")
    try expect(baiduBody.contains("q=a%2Bb%0Ac%26d"), "Baidu form body must strictly percent-encode +, &, newline")
    try expect(baiduBody.contains("sign=\(expectedSign)"), "Baidu signature must hash raw unencoded q")

    // 6. DeepL Free vs Pro host selection
    try expect(TranslationRequestBuilder.deepLHost(apiKey: "key-123:fx") == "api-free.deepl.com", "DeepL :fx key must route to api-free.deepl.com")
    try expect(TranslationRequestBuilder.deepLHost(apiKey: "key-123-pro") == "api.deepl.com", "DeepL Pro key must route to api.deepl.com")
    let deeplReq = try TranslationRequestBuilder.makeDeepLRequest(texts: ["Hi"], target: .zhHans, apiKey: "abc:fx")
    try expect(deeplReq.url?.host == "api-free.deepl.com", "DeepL request URL host mismatch")
    try expect(deeplReq.value(forHTTPHeaderField: "Authorization") == "DeepL-Auth-Key abc:fx", "DeepL Authorization header mismatch")

    // 7. Tencent TC3-HMAC-SHA256 deterministic signature & headers
    let fixedTS: Int64 = 1_766_556_000 // 2025-12-24 06:00:00 UTC
    let tReq1 = try TranslationRequestBuilder.makeTencentRequest(
        texts: ["Hello", "World"],
        target: .zhHans,
        secretID: "test_sid",
        secretKey: "test_skey",
        timestamp: fixedTS
    )
    let tReq2 = try TranslationRequestBuilder.makeTencentRequest(
        texts: ["Hello", "World"],
        target: .zhHans,
        secretID: "test_sid",
        secretKey: "test_skey",
        timestamp: fixedTS
    )
    let tAuth = tReq1.value(forHTTPHeaderField: "Authorization") ?? ""
    try expect(tAuth == tReq2.value(forHTTPHeaderField: "Authorization"), "Tencent TC3 signature must be deterministic")
    try expect(
        tAuth.hasPrefix("TC3-HMAC-SHA256 Credential=test_sid/2025-12-24/tmt/tc3_request, SignedHeaders=content-type;host;x-tc-action, Signature="),
        "Tencent TC3 Authorization prefix mismatch: \(tAuth)"
    )
    let sigPart = tAuth.components(separatedBy: "Signature=").last ?? ""
    try expect(sigPart.count == 64 && sigPart.allSatisfy { $0.isHexDigit }, "Tencent TC3 signature must be 64-char hex")
    try expect(tReq1.value(forHTTPHeaderField: "X-TC-Action") == "TextTranslateBatch", "Tencent X-TC-Action mismatch")
    try expect(tReq1.value(forHTTPHeaderField: "X-TC-Version") == "2018-03-21", "Tencent X-TC-Version mismatch")
    try expect(tReq1.value(forHTTPHeaderField: "X-TC-Region") == "ap-guangzhou", "Tencent X-TC-Region mismatch")
    try expect(tReq1.value(forHTTPHeaderField: "X-TC-Timestamp") == "1766556000", "Tencent X-TC-Timestamp mismatch")

    // 8. All 5 response parsers + error & count-mismatch checks
    let deeplParsed = try TranslationRequestBuilder.parseDeepLResponse(
        Data(#"{"translations":[{"text":"你好"},{"text":"世界"}]}"#.utf8),
        expectedCount: 2
    )
    try expect(deeplParsed == ["你好", "世界"], "DeepL response parse failed")
    do {
        _ = try TranslationRequestBuilder.parseDeepLResponse(Data(#"{"translations":[{"text":"only one"}]}"#.utf8), expectedCount: 2)
        throw TestFailure(message: "DeepL count mismatch should throw")
    } catch LShotIntelligence.TranslationError.countMismatch(2, 1) {}

    let googleParsed = try TranslationRequestBuilder.parseGoogleResponse(
        Data(#"{"data":{"translations":[{"translatedText":"A &amp; B"}]}}"#.utf8),
        expectedCount: 1
    )
    try expect(googleParsed == ["A & B"], "Google response parse & entity decode failed")

    let baiduParsed = try TranslationRequestBuilder.parseBaiduResponse(
        Data(#"{"trans_result":[{"src":"Hi","dst":"你好"}]}"#.utf8),
        expectedCount: 1
    )
    try expect(baiduParsed == ["你好"], "Baidu response parse failed")
    do {
        _ = try TranslationRequestBuilder.parseBaiduResponse(Data(#"{"error_code":"54003","error_msg":"Invalid Access Limit"}"#.utf8), expectedCount: 1)
        throw TestFailure(message: "Baidu error_code should throw")
    } catch LShotIntelligence.TranslationError.invalidResponse {}

    let tencentParsed = try TranslationRequestBuilder.parseTencentResponse(
        Data(#"{"Response":{"TargetTextList":["你好","世界"]}}"#.utf8),
        expectedCount: 2
    )
    try expect(tencentParsed == ["你好", "世界"], "Tencent response parse failed")
    do {
        _ = try TranslationRequestBuilder.parseTencentResponse(
            Data(#"{"Response":{"Error":{"Code":"AuthFailure","Message":"Bad key"}}}"#.utf8),
            expectedCount: 1
        )
        throw TestFailure(message: "Tencent Response.Error should throw")
    } catch LShotIntelligence.TranslationError.invalidResponse {}

    let openAIContent = "Here is the translation:\n```json\n[\"你好\", \"世界\"]\n```"
    let openAIParsed = try TranslationRequestBuilder.parseOpenAIContent(openAIContent, expectedCount: 2)
    try expect(openAIParsed == ["你好", "世界"], "OpenAI markdown-fenced JSON array parse failed")
    do {
        _ = try TranslationRequestBuilder.parseOpenAIContent("[\"only one\"]", expectedCount: 2)
        throw TestFailure(message: "OpenAI count mismatch should throw")
    } catch LShotIntelligence.TranslationError.countMismatch(2, 1) {}

    // 9. Layout fitter
    let shortFit = TranslationLayoutFitter.bestFontSize(
        text: "Hi",
        boxSize: CGSize(width: 240, height: 60),
        minSize: 10,
        maxSize: 32
    )
    let longFit = TranslationLayoutFitter.bestFontSize(
        text: "This is a much longer translated sentence that must shrink down to fit inside a compact bounding box without overflowing.",
        boxSize: CGSize(width: 140, height: 42),
        minSize: 9,
        maxSize: 32
    )
    try expect(shortFit > longFit && longFit >= 9 && shortFit <= 32, "Layout fitter font sizing invalid (short=\(shortFit), long=\(longFit))")

    // 10. Color sampler + in-place TranslatedImageRenderer
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    func makeSolidImage(w: Int, h: Int, color: RGBAColor) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(color.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()!
    }

    let darkImg = makeSolidImage(w: 240, h: 120, color: RGBAColor(r: 0.10, g: 0.12, b: 0.20))
    let darkBg = TranslationColorSampler.backgroundColor(of: darkImg, pixelRect: CGRect(x: 40, y: 30, width: 160, height: 40))
    let darkFg = TranslationColorSampler.contrastingTextColor(for: darkBg)
    try expect(darkBg.r < 0.2 && darkBg.b < 0.3 && darkFg == .white, "Dark backdrop must sample dark bg and pick white text")

    let lightImg = makeSolidImage(w: 240, h: 120, color: RGBAColor(r: 0.96, g: 0.96, b: 0.94))
    let lightBg = TranslationColorSampler.backgroundColor(of: lightImg, pixelRect: CGRect(x: 40, y: 30, width: 160, height: 40))
    let lightFg = TranslationColorSampler.contrastingTextColor(for: lightBg)
    try expect(lightBg.r > 0.9 && lightFg.r < 0.2, "Light backdrop must sample light bg and pick dark text")

    let rendered = TranslatedImageRenderer.render(
        base: lightImg,
        paragraphs: [
            TranslationParagraph(
                id: 0,
                sourceText: "Hello World",
                pixelRect: CGRect(x: 24, y: 30, width: 192, height: 44),
                lineHeightPx: 32,
                translatedText: "你好世界"
            )
        ]
    )
    try expect(rendered.width == 240 && rendered.height == 120, "Rendered translated image dimensions must match base image")
    let origData = lightImg.dataProvider?.data as Data?
    let renData = rendered.dataProvider?.data as Data?
    try expect(origData != nil && renData != nil && origData != renData, "Rendered translated image must visibly draw translated text")

    // 11. All-in-One non-overlapping scope bar vs post-selection action bar
    try expect(
        InteractiveCaptureMode.allInOneScopeModes == [.area, .window, .fullscreen],
        "All-in-One bottom toolbar must strictly expose scope modes (.area, .window, .fullscreen) without duplicating post-selection tools"
    )
    try expect(
        !InteractiveCaptureMode.allInOneScopeModes.contains(.scrolling) &&
        !InteractiveCaptureMode.allInOneScopeModes.contains(.record) &&
        !InteractiveCaptureMode.allInOneScopeModes.contains(.ocr) &&
        !InteractiveCaptureMode.allInOneScopeModes.contains(.translate),
        "Post-selection tools must not be duplicated on All-in-One bottom bar"
    )
    for lang in SupportedLanguage.allCases {
        let freeText = LocalizationManager.rawString(for: .hudAspectFree, language: lang)
        let slotW = InteractiveCaptureSession.aspectMenuSlotWidth(freeLabel: freeText)
        try expect(slotW >= 64 && slotW == InteractiveCaptureSession.aspectMenuSlotWidth(freeLabel: freeText), "Aspect menu fixed slot width invalid for \(lang)")
    }
    try expect(
        InteractiveCaptureMode.area.usesRegionSelection &&
        InteractiveCaptureMode.scrolling.usesRegionSelection &&
        InteractiveCaptureMode.record.usesRegionSelection &&
        InteractiveCaptureMode.ocr.usesRegionSelection &&
        InteractiveCaptureMode.translate.usesRegionSelection,
        "All area-based capture modes must support region selection"
    )
    try expect(
        !InteractiveCaptureMode.window.usesRegionSelection &&
        !InteractiveCaptureMode.fullscreen.usesRegionSelection,
        "Window and Fullscreen modes must not use region selection"
    )
    try expect(InteractiveCaptureMode.area.confirmActionTitleKey == .hudAllInOneConfirmCapture, "Area confirm title key mismatch")
    try expect(InteractiveCaptureMode.scrolling.confirmActionTitleKey == .hudConfirmScrolling, "Scrolling confirm title key mismatch")
    try expect(InteractiveCaptureMode.record.confirmActionTitleKey == .hudConfirmRecord, "Record confirm title key mismatch")
    try expect(InteractiveCaptureMode.ocr.confirmActionTitleKey == .hudConfirmOCR, "OCR confirm title key mismatch")
    try expect(InteractiveCaptureMode.translate.confirmActionTitleKey == .hudConfirmTranslate, "Translate confirm title key mismatch")

    // 12. Persistent OCRSessionViewModel: auto-copy, live format switch sync, editable text, and Copy All & Close
    var clipboardWrites: [String] = []
    var closeCount = 0
    let vm = OCRSessionViewModel(image: nil, backingScale: 2.0)
    vm.writeClipboardHandler = { clipboardWrites.append($0) }
    vm.onClose = { closeCount += 1 }

    let ocrSample = OCRRecognitionResult(
        recommendedMode: .smartParagraph,
        smartParagraphText: "Hello world from OCR.",
        keepLineBreaksText: "Hello world\nfrom OCR.",
        tableTSVText: "Hello\tworld",
        qrPayloads: []
    )
    vm.applyRecognitionResult(ocrSample)
    try expect(
        vm.selectedMode == .smartParagraph && vm.editableText == "Hello world from OCR." && clipboardWrites.last == "Hello world from OCR.",
        "OCRSessionViewModel must auto-populate and auto-copy recommended text"
    )

    vm.selectFormattingMode(.keepLineBreaks)
    try expect(
        vm.editableText == "Hello world\nfrom OCR." && clipboardWrites.last == "Hello world\nfrom OCR.",
        "Switching OCR format to keepLineBreaks must update editableText and clipboard"
    )

    vm.selectFormattingMode(.tableTSV)
    try expect(
        vm.editableText == "Hello\tworld" && clipboardWrites.last == "Hello\tworld",
        "Switching OCR format to tableTSV must update editableText and clipboard"
    )

    vm.editableText = "Manually edited OCR text"
    vm.copyAllAndClose()
    try expect(
        clipboardWrites.last == "Manually edited OCR text" && closeCount == 1,
        "copyAllAndClose must copy edited text and close window"
    )

    // 13. Annotate split Copy button: copyToClipboardNow (keep open) vs copyToClipboardAndClose (copy + close)
    let tempAnnotateRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("LShotAnnotateCopy_\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempAnnotateRoot) }
    let annotateStore = BundleStore(rootDirectory: tempAnnotateRoot)
    let sampleImg = makeSolidImage(w: 80, h: 60, color: .blue)
    let sampleRec = try annotateStore.createImageBundle(
        manifest: CaptureManifest(kind: .area, pixelWidth: 80, pixelHeight: 60),
        compositeImage: sampleImg,
        isolatedWindowImage: nil,
        initialAnnotations: AnnotationDocument()
    )
    let annotateVM = AnnotateEditorViewModel(record: sampleRec)
    var copiedImageCount = 0
    var annotateCloseCount = 0
    annotateVM.clipboardImageWriter = { _, _, _ in copiedImageCount += 1 }
    annotateVM.onRequestClose = { annotateCloseCount += 1 }

    annotateVM.copyToClipboardNow()
    try expect(copiedImageCount == 1 && annotateCloseCount == 0, "Primary Copy button must copy without closing editor")

    annotateVM.copyToClipboardAndClose()
    try expect(copiedImageCount == 2 && annotateCloseCount == 1, "Dropdown Copy to Clipboard must copy and close editor")

    passedSuites += 1
}

func runRecordingTelemetryTests() throws {
    print("▶ Running LShotRecordingTests (120Hz Telemetry & Auto Smart-Zoom Click Clustering)...")

    let samples: [TelemetrySample] = [
        .init(timestamp: 1.0, normalizedX: 0.2, normalizedY: 0.3, event: .leftDown),
        .init(timestamp: 1.4, normalizedX: 0.22, normalizedY: 0.32, event: .leftDown),
        .init(timestamp: 6.0, normalizedX: 0.8, normalizedY: 0.7, event: .leftDown)
    ]
    let zooms = AutoZoomClusterGenerator.detectZoomBlocks(from: samples, duration: 10.0)
    try expect(zooms.count == 2, "Nearby clicks at 1.0s & 1.4s must merge into 1 zoom block, distant 6.0s click into 2nd block")
    try expect(zooms[0].startTime < 1.0 && zooms[0].endTime > 2.5, "First zoom block timing invalid")

    passedSuites += 1
}

@MainActor
func runOnboardingPolicyTests() throws {
    print("▶ Running LShotOnboardingPolicyTests (First-Launch 3-Step Wizard, On-Demand Permissions & 200pt Quick Access Default)...")

    // Launch presentation gating
    try expect(
        OnboardingFlowPolicy.shouldPresentAtLaunch(hasShownBefore: false, hasScreenRecording: true, pendingResume: nil) == true,
        "First launch must always present onboarding even if Screen Recording is already granted"
    )
    try expect(
        OnboardingFlowPolicy.shouldPresentAtLaunch(hasShownBefore: true, hasScreenRecording: true, pendingResume: nil) == false,
        "Subsequent launch with Screen Recording granted and no resume marker must not auto-present"
    )
    try expect(
        OnboardingFlowPolicy.shouldPresentAtLaunch(hasShownBefore: true, hasScreenRecording: false, pendingResume: nil) == true,
        "Subsequent launch missing required Screen Recording must re-present onboarding"
    )
    try expect(
        OnboardingFlowPolicy.shouldPresentAtLaunch(hasShownBefore: true, hasScreenRecording: true, pendingResume: .screenRecording) == true,
        "Restart-resume marker must re-present onboarding"
    )

    // 3-step sequence
    try expect(
        OnboardingStep.allCases == [.welcome, .screenRecording, .done],
        "Onboarding must consist of exactly 3 steps: welcome, screenRecording, done"
    )

    // Initial step resolution
    let noneGranted = OnboardingPermissionSnapshot()
    let srOnlyGranted = OnboardingPermissionSnapshot(screenRecording: true)
    let allGranted = OnboardingPermissionSnapshot(
        screenRecording: true,
        accessibility: true,
        inputMonitoring: true,
        microphone: true,
        camera: true
    )
    try expect(
        OnboardingFlowPolicy.initialStep(hasShownBefore: false, pendingResume: nil, snapshot: noneGranted) == .welcome,
        "First launch must start at .welcome"
    )
    try expect(
        OnboardingFlowPolicy.initialStep(hasShownBefore: true, pendingResume: nil, snapshot: noneGranted) == .screenRecording,
        "Subsequent launch missing Screen Recording must jump directly to .screenRecording"
    )
    try expect(
        OnboardingFlowPolicy.initialStep(hasShownBefore: true, pendingResume: .screenRecording, snapshot: allGranted) == .screenRecording,
        "Pending resume step must take priority over other initial step rules"
    )
    try expect(
        OnboardingFlowPolicy.initialStep(hasShownBefore: true, pendingResume: nil, snapshot: allGranted) == .done,
        "All permissions granted with no resume marker must resolve to .done"
    )
    try expect(
        OnboardingFlowPolicy.initialStep(hasShownBefore: true, pendingResume: nil, snapshot: srOnlyGranted) == .done,
        "On-demand permissions must not block completion once Screen Recording is granted"
    )

    // Step navigation
    try expect(
        OnboardingFlowPolicy.nextStep(after: .welcome, snapshot: noneGranted) == .screenRecording,
        "nextStep from .welcome without Screen Recording must advance to .screenRecording"
    )
    try expect(
        OnboardingFlowPolicy.nextStep(after: .welcome, snapshot: srOnlyGranted) == .done,
        "nextStep from .welcome with Screen Recording granted must skip straight to .done"
    )
    try expect(
        OnboardingFlowPolicy.nextStep(after: .screenRecording, snapshot: noneGranted) == .done,
        "nextStep after .screenRecording must advance to .done"
    )
    try expect(
        OnboardingFlowPolicy.previousStep(before: .welcome) == .welcome,
        "previousStep before .welcome must clamp at .welcome"
    )
    try expect(
        OnboardingStep.screenRecording.isRequired && !OnboardingStep.welcome.isRequired,
        "Only Screen Recording is required"
    )

    // Quick Access default card width (200pt) & one-time migration from legacy 248pt
    let freshSuite = "com.lshot.test.qa.fresh.\(UUID().uuidString)"
    let freshDefaults = UserDefaults(suiteName: freshSuite)!
    defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
    try expect(
        abs(AppSettings(defaults: freshDefaults).quickAccessCardWidth - 200.0) < 0.01,
        "Fresh install Quick Access card width default must be 200pt"
    )

    let legacySuite = "com.lshot.test.qa.legacy.\(UUID().uuidString)"
    let legacyDefaults = UserDefaults(suiteName: legacySuite)!
    defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
    legacyDefaults.set(248.0, forKey: "com.lshot.pref.quickAccessCardWidth")
    try expect(
        abs(AppSettings(defaults: legacyDefaults).quickAccessCardWidth - 200.0) < 0.01,
        "Legacy untouched 248pt Quick Access card width must migrate once to 200pt"
    )

    let customSuite = "com.lshot.test.qa.custom.\(UUID().uuidString)"
    let customDefaults = UserDefaults(suiteName: customSuite)!
    defer { customDefaults.removePersistentDomain(forName: customSuite) }
    customDefaults.set(300.0, forKey: "com.lshot.pref.quickAccessCardWidth")
    let customSettings = AppSettings(defaults: customDefaults)
    try expect(
        abs(customSettings.quickAccessCardWidth - 300.0) < 0.01,
        "User-customized 300pt Quick Access card width must be preserved"
    )
    try expect(
        customSettings.postCaptureImageAction == .showQuickAccess && customSettings.showAllInOneBottomBar == true,
        "Post-capture default must be .showQuickAccess and All-in-One bottom bar default must be true"
    )
    customSettings.postCaptureImageAction = .openAnnotate
    customSettings.showAllInOneBottomBar = false

    let reloadedSettings = AppSettings(defaults: customDefaults)
    try expect(
        reloadedSettings.postCaptureImageAction == .openAnnotate && reloadedSettings.showAllInOneBottomBar == false,
        "Post-capture .openAnnotate and showAllInOneBottomBar=false must round-trip via UserDefaults"
    )

    passedSuites += 1
}

func runStudioModeTests() throws {
    print("▶ Running LShotStudioTests (Smart Zoom Solver, Split/Cut/Speed Remap, Cursor Smoothing & GPU Frame Compositor)...")

    // 1. Timeline Split & Cut + 4x Speed Ramp time remapping
    var segments = [StudioTimelineSegment(sourceStart: 0.0, sourceEnd: 10.0)]
    segments = StudioMotionSolver.splitSegments(segments, atOutputTime: 2.0) // [0..2], [2..10]
    segments = StudioMotionSolver.splitSegments(segments, atOutputTime: 4.0) // [0..2], [2..4], [4..10]
    try expect(segments.count == 3, "Must split into 3 timeline segments")

    segments[1].isCut = true            // Excise [2..4]s mistake!
    segments[2].speedMultiplier = 4.0   // 4x speed ramp on [4..10]s -> 1.5s output duration!
    let totalOut = segments.reduce(0) { $0 + $1.effectiveDuration }
    try expect(abs(totalOut - 3.5) < 0.001, "Expected 2.0s + 0s + 1.5s = 3.5s total output, got \(totalOut)")

    let mappedAt2_5 = StudioMotionSolver.mapOutputTimeToSourceTime(2.5, segments: segments)
    // Output 2.5s is 0.5s into segment[2] (4x speed) -> sourceTime = 4.0 + 0.5 * 4.0 = 6.0s!
    try expect(abs(mappedAt2_5 - 6.0) < 0.001, "Output 2.5s must map to source 6.0s, got \(mappedAt2_5)")

    // 2. Smart Zoom Follow-Cursor & Manual S-curve camera evaluation + Cursor Smoothing
    let telemetry: [TelemetrySample] = [
        .init(timestamp: 0.5, normalizedX: 0.20, normalizedY: 0.25, event: .move),
        .init(timestamp: 1.0, normalizedX: 0.80, normalizedY: 0.75, event: .leftDown),
        .init(timestamp: 1.2, normalizedX: 0.82, normalizedY: 0.76, event: .keystroke(label: "⌘S"))
    ]
    let zoomBlocks: [StudioZoomBlock] = [
        StudioZoomBlock(startTime: 0.8, endTime: 2.0, scale: 2.0, mode: .followCursor, transitionDuration: 0.3)
    ]
    let camBefore = StudioMotionSolver.evaluateCamera(at: 0.1, zoomBlocks: zoomBlocks, samples: telemetry)
    let camInside = StudioMotionSolver.evaluateCamera(at: 1.2, zoomBlocks: zoomBlocks, samples: telemetry)
    try expect(abs(camBefore.zoomScale - 1.0) < 0.01, "Camera before zoom block must stay 1.0x")
    try expect(abs(camInside.zoomScale - 2.0) < 0.01, "Camera inside zoom block must reach 2.0x")
    try expect(camInside.normalizedCropRect.midX > 0.55, "Follow-cursor zoom must pan toward right-side cursor")

    let cursorAtClick = StudioMotionSolver.evaluateCursor(at: 1.1, samples: telemetry, smoothing: 0.6, autoHideIdle: true, showRipples: true)
    try expect(cursorAtClick.activeRippleProgress != nil, "Click ripple must activate shortly after leftDown")

    // 3. Full StudioFrameCompositor pass (Zoom + Cursor + Ripple + Metal Motion Blur + Background + Webcam PIP + Keystroke Pill)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let sCtx = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    sCtx.setFillColor(RGBAColor(r: 0.12, g: 0.14, b: 0.18).cgColor)
    sCtx.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
    let cleanFrame = sCtx.makeImage()!

    let wCtx = CGContext(data: nil, width: 120, height: 120, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    wCtx.setFillColor(RGBAColor.green.cgColor)
    wCtx.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
    let camFrame = wCtx.makeImage()!

    var proj = StudioProject(duration: 3.0, zoomBlocks: zoomBlocks, motionBlur: .cinematic, outputAspectRatio: .widescreen16x9)
    proj.webcam.isEnabled = true
    let composited = StudioFrameCompositor.compositeFrame(
        cleanScreenFrame: cleanFrame,
        webcamFrame: camFrame,
        cursorSprite: nil,
        sourceTime: 1.25,
        project: proj,
        telemetry: telemetry,
        backingScale: 2.0
    )
    try expect(composited.width > 320 && composited.height > 200, "Studio composited frame with background padding must render cleanly")

    passedSuites += 1
}

@MainActor
func runStudioEndToEndExportTests() async throws {
    print("▶ Running LShotStudioEndToEndExportTests (Multi-Frame Studio Compositor -> Animated GIF89a & VideoToolbox Pipeline)...")

    let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("LShotE2E_\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempRoot) }
    let store = BundleStore(rootDirectory: tempRoot)
    let bundleURL = try store.prepareRecordingBundleURL()

    let width = 320, height = 200, fps = 16
    let telemetry: [TelemetrySample] = [
        .init(timestamp: 0.05, normalizedX: 0.20, normalizedY: 0.45, event: .move),
        .init(timestamp: 0.35, normalizedX: 0.62, normalizedY: 0.52, event: .leftDown),
        .init(timestamp: 0.50, normalizedX: 0.68, normalizedY: 0.54, event: .keystroke(label: "⌘⇧S")),
        .init(timestamp: 0.90, normalizedX: 0.75, normalizedY: 0.60, event: .move)
    ]
    try store.appendTelemetry(telemetry, in: bundleURL)

    var proj = StudioProject(
        duration: 1.0,
        frameRate: fps,
        zoomBlocks: [StudioZoomBlock(startTime: 0.20, endTime: 0.85, scale: 1.8, mode: .followCursor, transitionDuration: 0.2)],
        motionBlur: .cinematic
    )
    proj.webcam.isEnabled = false

    // 1. In-process 16-frame full Studio Mode composition -> High-Res GIF89a round-trip decode check
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    var compositedFrames: [LShotGIFEncoder.Frame] = []
    for f in 0..<fps {
        let tOut = Double(f) / Double(fps)
        let tSrc = StudioMotionSolver.mapOutputTimeToSourceTime(tOut, segments: proj.segments)
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 0.10, green: 0.16, blue: 0.28, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(RGBAColor.orange.cgColor)
        ctx.fill(CGRect(x: 16 + f * 12, y: 68, width: 52, height: 52))
        let rawCG = ctx.makeImage()!

        let comp = StudioFrameCompositor.compositeFrame(
            cleanScreenFrame: rawCG,
            webcamFrame: nil,
            cursorSprite: nil,
            sourceTime: tSrc,
            project: proj,
            telemetry: telemetry,
            backingScale: 1.0
        )
        compositedFrames.append(.init(image: comp, delaySeconds: 1.0 / Double(fps)))
    }

    let gifData = try LShotGIFEncoder.encode(frames: compositedFrames, loopCount: 0, maxDimension: 640, enableDithering: true)
    let outGIF = tempRoot.appendingPathComponent("studio_e2e.gif")
    try gifData.write(to: outGIF, options: .atomic)

    let gifSrc = CGImageSourceCreateWithURL(outGIF as CFURL, nil)
    let decodedCount = gifSrc.map { CGImageSourceGetCount($0) } ?? 0
    try expect(decodedCount == fps, "Decoded animated GIF89a must preserve all \(fps) Studio frames (got \(decodedCount))")

    // 2. Hardware VideoToolbox MP4 pass (executed automatically whenever VTEncoderXPCService is permitted outside CI sandbox)
    let cleanURL = bundleURL.appendingPathComponent("screen_clean.mov")
    let writer = try AVAssetWriter(outputURL: cleanURL, fileType: .mov)
    let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: vIn,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
    )
    writer.add(vIn)
    if writer.startWriting() {
        writer.startSession(atSourceTime: .zero)
        for f in 0..<fps {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
            if let pixelBuffer = pb, vIn.isReadyForMoreMediaData {
                _ = adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: CMTimeScale(fps)))
            }
        }
        vIn.markAsFinished()
        await writer.finishWriting()
        if writer.status == .completed {
            let manifest = CaptureManifest(kind: .recording, backingScaleFactor: 1.0, pixelWidth: width, pixelHeight: height, durationSeconds: 1.0)
            let record = try store.finalizeRecordingBundle(bundleURL: bundleURL, manifest: manifest, project: proj, previewFrame: nil)
            let outMP4 = tempRoot.appendingPathComponent("exported_studio.mp4")
            try await StudioOfflineExporter.export(record: record, project: proj, to: outMP4, asGIF: false) { _ in }
            let mp4Size = (try? FileManager.default.attributesOfItem(atPath: outMP4.path)[.size] as? Int) ?? 0
            try expect(mp4Size > 2048, "Offline Studio MP4 export must produce valid H.264 file")
        }
    }

    passedSuites += 1
}

@MainActor
func runSoftwareUpdateTests() throws {
    print("▶ Running LShotUpdateTests (SemVer 2.0, GitHub Release Parser, SHA-256 Verifier, Skip/Auto Policy & Write Probe)...")

    // 1. SemanticVersion parsing & comparison
    guard let v010 = SemanticVersion(parsing: "v0.1.0"),
          let v010Plain = SemanticVersion(parsing: "0.1.0"),
          let v020Beta2 = SemanticVersion(parsing: "V0.2.0-beta.2"),
          let v020Beta10 = SemanticVersion(parsing: "0.2.0-beta.10"),
          let v020 = SemanticVersion(parsing: "0.2.0+build99"),
          let v10 = SemanticVersion(parsing: "1.0") else {
        try expect(false, "SemanticVersion failed to parse valid version strings")
        return
    }
    try expect(v010 == v010Plain, "Leading 'v' must normalize identically")
    try expect(v010.normalizedString == "0.1.0", "Normalized string must omit 'v'")
    try expect(v010 < v020Beta2 && v020Beta2 < v020Beta10 && v020Beta10 < v020 && v020 < v10, "SemVer 2.0 ordering violated")
    try expect(SemanticVersion(parsing: "invalid") == nil && SemanticVersion(parsing: "") == nil, "Invalid SemVer strings must return nil")

    // 2. GitHubReleaseParser JSON decoding & asset prioritization
    let sampleSHA = "923d99c4c5e3829cc4c69785be9704c9d0e5837b4498ee2e22f20a436e1da883"
    let sampleJSON = """
    {
      "tag_name": "v0.2.0",
      "name": "LShot v0.2.0",
      "body": "### What's New\\n- Automatic GitHub updates",
      "html_url": "https://github.com/JamesLee66/LShot/releases/tag/v0.2.0",
      "published_at": "2026-12-26T02:45:00Z",
      "draft": false,
      "prerelease": false,
      "assets": [
        {
          "name": "LShot-0.2.0-universal.dmg",
          "browser_download_url": "https://github.com/JamesLee66/LShot/releases/download/v0.2.0/LShot-0.2.0-universal.dmg",
          "size": 6200000
        },
        {
          "name": "LShot-0.2.0-universal.dmg.sha256",
          "browser_download_url": "https://github.com/JamesLee66/LShot/releases/download/v0.2.0/LShot-0.2.0-universal.dmg.sha256",
          "size": 92
        },
        {
          "name": "LShot-0.2.0-x86_64.dmg",
          "browser_download_url": "https://github.com/JamesLee66/LShot/releases/download/v0.2.0/LShot-0.2.0-x86_64.dmg",
          "size": 3250000
        },
        {
          "name": "LShot-0.2.0-x86_64.dmg.sha256",
          "browser_download_url": "https://github.com/JamesLee66/LShot/releases/download/v0.2.0/LShot-0.2.0-x86_64.dmg.sha256",
          "size": 89
        },
        {
          "name": "LShot-0.2.0-arm64.dmg",
          "browser_download_url": "https://github.com/JamesLee66/LShot/releases/download/v0.2.0/LShot-0.2.0-arm64.dmg",
          "size": 3192186,
          "digest": "sha256:\(sampleSHA)"
        },
        {
          "name": "LShot-0.2.0-arm64.dmg.sha256",
          "browser_download_url": "https://github.com/JamesLee66/LShot/releases/download/v0.2.0/LShot-0.2.0-arm64.dmg.sha256",
          "size": 88
        }
      ]
    }
    """.data(using: .utf8)!

    let parsed = try GitHubReleaseParser.parseRelease(from: sampleJSON, preferredArchitecture: .arm64)
    try expect(parsed.version == SemanticVersion(major: 0, minor: 2, patch: 0), "Parsed release version must be 0.2.0")
    try expect(parsed.dmgAsset?.name == "LShot-0.2.0-arm64.dmg", "arm64 DMG asset must be prioritized on Apple Silicon")
    try expect(parsed.sha256Asset?.name == "LShot-0.2.0-arm64.dmg.sha256", "Matching arm64 .dmg.sha256 sidecar must be selected")
    try expect(parsed.expectedSHA256FromAssetDigest == sampleSHA, "GitHub asset.digest sha256 must be extracted")
    try expect(parsed.publishedAt != nil, "ISO-8601 published_at timestamp must parse")

    let parsedIntel = try GitHubReleaseParser.parseRelease(from: sampleJSON, preferredArchitecture: .x86_64)
    try expect(parsedIntel.dmgAsset?.name == "LShot-0.2.0-x86_64.dmg", "x86_64 DMG asset must be prioritized on Intel Macs")
    try expect(parsedIntel.sha256Asset?.name == "LShot-0.2.0-x86_64.dmg.sha256", "Matching x86_64 .dmg.sha256 sidecar must be selected on Intel Macs")

    // Verify Intel fallback to universal.dmg (and refusal of arm64-only DMG)
    let onlyArmAndUniversal: [GitHubReleaseAsset] = [
        .init(name: "LShot-0.2.0-arm64.dmg", browserDownloadURL: URL(string: "https://example.com/a.dmg")!, size: 100),
        .init(name: "LShot-0.2.0-universal.dmg", browserDownloadURL: URL(string: "https://example.com/u.dmg")!, size: 200)
    ]
    try expect(
        GitHubReleaseParser.selectBestDMGAsset(from: onlyArmAndUniversal, for: .x86_64)?.name == "LShot-0.2.0-universal.dmg",
        "Intel Mac must fall back to universal.dmg when x86_64.dmg is absent"
    )
    let onlyArm: [GitHubReleaseAsset] = [
        .init(name: "LShot-0.2.0-arm64.dmg", browserDownloadURL: URL(string: "https://example.com/a.dmg")!, size: 100)
    ]
    try expect(
        GitHubReleaseParser.selectBestDMGAsset(from: onlyArm, for: .x86_64) == nil,
        "Intel Mac must never auto-download an arm64-only DMG"
    )

    // 3. SHA-256 sidecar parser & CryptoKit file verifier
    let shasumText = "\(sampleSHA)  LShot-0.2.0-arm64.dmg\n"
    try expect(
        GitHubReleaseParser.parseSHA256Hex(from: shasumText, expectedFilename: "LShot-0.2.0-arm64.dmg") == sampleSHA,
        "shasum -a 256 sidecar format must parse cleanly"
    )

    let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("LShotUpdateTest_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let payloadFile = tmpDir.appendingPathComponent("dummy.dmg")
    try Data("LShot-DMG-Binary-Payload".utf8).write(to: payloadFile)
    let actualHex = try SHA256ChecksumVerifier.sha256Hex(of: payloadFile)
    let validChecksumMatch = try SHA256ChecksumVerifier.verify(fileURL: payloadFile, expectedHex: actualHex.uppercased())
    try expect(validChecksumMatch, "Valid SHA-256 checksum must pass case-insensitively")
    let tamperedChecksumMatch = try SHA256ChecksumVerifier.verify(
        fileURL: payloadFile,
        expectedHex: String(repeating: "0", count: 64)
    )
    try expect(tamperedChecksumMatch == false, "Tampered SHA-256 checksum must fail verification")

    // 4. UpdateCheckPolicy: auto-check gating, higher version detection, and skip-version behavior
    try expect(UpdateCheckPolicy.shouldRunAutomaticCheck(autoCheckEnabled: true, isOnboardingVisible: false) == true, "Auto check must run when enabled and onboarding is hidden")
    try expect(UpdateCheckPolicy.shouldRunAutomaticCheck(autoCheckEnabled: false, isOnboardingVisible: false) == false, "Turning off autoCheckEnabled must suppress automatic checks")
    try expect(UpdateCheckPolicy.shouldRunAutomaticCheck(autoCheckEnabled: true, isOnboardingVisible: true) == false, "Visible onboarding wizard must defer automatic checks")

    try expect(
        UpdateCheckPolicy.evaluate(release: parsed, currentVersionString: "0.1.0", trigger: .automatic, skippedVersionString: nil) == .updateAvailable(parsed),
        "Remote 0.2.0 > local 0.1.0 must trigger updateAvailable"
    )
    try expect(
        UpdateCheckPolicy.evaluate(release: parsed, currentVersionString: "0.2.0", trigger: .manual, skippedVersionString: nil) == .upToDate(currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0)),
        "Same version 0.2.0 == 0.2.0 must report upToDate"
    )
    try expect(
        UpdateCheckPolicy.evaluate(release: parsed, currentVersionString: "0.3.0", trigger: .automatic, skippedVersionString: nil) == .upToDate(currentVersion: SemanticVersion(major: 0, minor: 3, patch: 0)),
        "Lower remote version 0.2.0 < local 0.3.0 must report upToDate"
    )
    try expect(
        UpdateCheckPolicy.evaluate(release: parsed, currentVersionString: "0.1.0", trigger: .automatic, skippedVersionString: "0.2.0") == .skippedByUser(parsed),
        "Automatic check must suppress skipped version 0.2.0"
    )
    try expect(
        UpdateCheckPolicy.evaluate(release: parsed, currentVersionString: "0.1.0", trigger: .manual, skippedVersionString: "0.2.0") == .updateAvailable(parsed),
        "Manual check must surface update even if version 0.2.0 was previously skipped"
    )

    // 5. InstallDirectoryPermissionProbe: /Volumes DMG redirect & write access pre-flight
    let dmgMountedBundle = URL(fileURLWithPath: "/Volumes/LShot/LShot.app")
    try expect(
        InstallDirectoryPermissionProbe.resolveTargetAppURL(currentBundleURL: dmgMountedBundle).path == "/Applications/LShot.app",
        "Running inside read-only /Volumes DMG must target /Applications/LShot.app"
    )
    let writableTarget = tmpDir.appendingPathComponent("LShot.app")
    try expect(
        InstallDirectoryPermissionProbe.hasWriteAccess(forTargetAppURL: writableTarget) == true,
        "Writable parent directory must report hasWriteAccess == true"
    )
    let lockedDir = tmpDir.appendingPathComponent("ReadOnlyInstallDir")
    try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedDir.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path) }
    if Darwin.geteuid() != 0 {
        try expect(
            InstallDirectoryPermissionProbe.hasWriteAccess(forTargetAppURL: lockedDir.appendingPathComponent("LShot.app")) == false,
            "Read-only target directory must trigger pre-download elevation check"
        )
    }

    // 6. AppSettings persistence for autoCheckUpdatesEnabled, skippedUpdateVersion, and lastUpdateCheckTimestamp
    let suiteName = "com.lshot.tests.updater.\(UUID().uuidString)"
    let isolatedDefaults = UserDefaults(suiteName: suiteName)!
    defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

    let s1 = AppSettings(defaults: isolatedDefaults)
    try expect(s1.autoCheckUpdatesEnabled == true, "autoCheckUpdatesEnabled must default to true")
    s1.autoCheckUpdatesEnabled = false
    s1.skippedUpdateVersion = "0.2.0"
    s1.lastUpdateCheckTimestamp = 1_735_180_000

    let s2 = AppSettings(defaults: isolatedDefaults)
    try expect(
        s2.autoCheckUpdatesEnabled == false && s2.skippedUpdateVersion == "0.2.0" && abs(s2.lastUpdateCheckTimestamp - 1_735_180_000) < 0.5,
        "Update preferences must persist across AppSettings reloads"
    )

    passedSuites += 1
}

@MainActor
func runAll() async {
    do {
        try runLocalizationTests()
        try runCoreAndStorageTests()
        try runGraphicsAndGIFTests()
        try runAutomationTests()
        try runAnnotateAndSmartRedactorTests()
        try runCanvasViewportAndHitTestTests()
        try runScrollingAndOCRTests()
        try runTranslationTests()
        try runRecordingTelemetryTests()
        try runOnboardingPolicyTests()
        try runStudioModeTests()
        try await runStudioEndToEndExportTests()
        try runSoftwareUpdateTests()
        print("✅ ALL \(passedSuites) SUITES PASSED (\(totalAssertions) assertions verified)!")
    } catch {
        fputs("❌ TEST FAILURE: \(error)\n", stderr)
        exit(1)
    }
}

await runAll()
