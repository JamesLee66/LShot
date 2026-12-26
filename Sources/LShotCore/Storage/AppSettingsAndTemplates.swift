import Foundation
import Combine
import AppKit
import AudioToolbox
import ServiceManagement

public enum DesktopHideMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case persistent
    case duringCaptureOnly

    public var id: String { rawValue }
}

public enum DesktopMaskFillSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case systemWallpaper
    case solidColor
    case customWallpaper

    public var id: String { rawValue }
}

public enum OverlayCorner: String, Codable, CaseIterable, Identifiable, Sendable {
    case bottomLeft
    case bottomRight
    case topLeft
    case topRight

    public var id: String { rawValue }
}

public enum PostCaptureImageAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case showQuickAccess
    case openAnnotate

    public var id: String { rawValue }
}

/// Persisted global user preferences driving LShot's zero-clutter workflow.
@MainActor
public final class AppSettings: ObservableObject {
    public static let shared = AppSettings()

    private let defaults: UserDefaults
    private let keyPrefix = "com.lshot.pref."

    @Published public var autoCopyToClipboard: Bool {
        didSet { defaults.set(autoCopyToClipboard, forKey: keyPrefix + "autoCopyToClipboard") }
    }
    @Published public var autoSaveToFolder: Bool {
        didSet { defaults.set(autoSaveToFolder, forKey: keyPrefix + "autoSaveToFolder") }
    }
    @Published public var exportFolderPath: String {
        didSet { defaults.set(exportFolderPath, forKey: keyPrefix + "exportFolderPath") }
    }
    @Published public var filenameTemplate: String {
        didSet { defaults.set(filenameTemplate, forKey: keyPrefix + "filenameTemplate") }
    }
    @Published public var keepRetina2x: Bool {
        didSet { defaults.set(keepRetina2x, forKey: keyPrefix + "keepRetina2x") }
    }
    @Published public var defaultImageFormat: ExportImageFormat {
        didSet { defaults.set(defaultImageFormat.rawValue, forKey: keyPrefix + "defaultImageFormat") }
    }
    @Published public var jpegQuality: Double {
        didSet { defaults.set(jpegQuality, forKey: keyPrefix + "jpegQuality") }
    }
    @Published public var playSoundEffects: Bool {
        didSet { defaults.set(playSoundEffects, forKey: keyPrefix + "playSoundEffects") }
    }
    @Published public var showCrosshair: Bool {
        didSet { defaults.set(showCrosshair, forKey: keyPrefix + "showCrosshair") }
    }
    @Published public var showMagnifier: Bool {
        didSet { defaults.set(showMagnifier, forKey: keyPrefix + "showMagnifier") }
    }
    @Published public var includeCursorInScreenshots: Bool {
        didSet { defaults.set(includeCursorInScreenshots, forKey: keyPrefix + "includeCursorInScreenshots") }
    }
    @Published public var selfTimerSeconds: Int {
        didSet { defaults.set(selfTimerSeconds, forKey: keyPrefix + "selfTimerSeconds") }
    }
    @Published public var quickAccessAutoDismissSeconds: Double {
        didSet { defaults.set(quickAccessAutoDismissSeconds, forKey: keyPrefix + "quickAccessAutoDismissSeconds") }
    }
    @Published public var quickAccessCorner: OverlayCorner {
        didSet { defaults.set(quickAccessCorner.rawValue, forKey: keyPrefix + "quickAccessCorner") }
    }
    @Published public var quickAccessCardWidth: Double {
        didSet { defaults.set(quickAccessCardWidth, forKey: keyPrefix + "quickAccessCardWidth") }
    }
    @Published public var closeOverlayAfterDragging: Bool {
        didSet { defaults.set(closeOverlayAfterDragging, forKey: keyPrefix + "closeOverlayAfterDragging") }
    }
    @Published public var freezeScreenDuringCapture: Bool {
        didSet { defaults.set(freezeScreenDuringCapture, forKey: keyPrefix + "freezeScreenDuringCapture") }
    }
    @Published public var add1pxScreenshotBorder: Bool {
        didSet { defaults.set(add1pxScreenshotBorder, forKey: keyPrefix + "add1pxScreenshotBorder") }
    }
    @Published public var drawShadowOnAnnotations: Bool {
        didSet { defaults.set(drawShadowOnAnnotations, forKey: keyPrefix + "drawShadowOnAnnotations") }
    }
    @Published public var desktopHideMode: DesktopHideMode {
        didSet { defaults.set(desktopHideMode.rawValue, forKey: keyPrefix + "desktopHideMode") }
    }
    @Published public var desktopMaskFillSource: DesktopMaskFillSource {
        didSet { defaults.set(desktopMaskFillSource.rawValue, forKey: keyPrefix + "desktopMaskFillSource") }
    }
    @Published public var desktopMaskSolidColor: RGBAColor {
        didSet { saveCodable(desktopMaskSolidColor, key: "desktopMaskSolidColor") }
    }
    @Published public var desktopMaskCustomImagePath: String? {
        didSet { defaults.set(desktopMaskCustomImagePath, forKey: keyPrefix + "desktopMaskCustomImagePath") }
    }
    @Published public var recordingFrameRate: Int {
        didSet { defaults.set(recordingFrameRate, forKey: keyPrefix + "recordingFrameRate") }
    }
    @Published public var recordSystemAudioByDefault: Bool {
        didSet { defaults.set(recordSystemAudioByDefault, forKey: keyPrefix + "recordSystemAudioByDefault") }
    }
    @Published public var recordMicByDefault: Bool {
        didSet { defaults.set(recordMicByDefault, forKey: keyPrefix + "recordMicByDefault") }
    }
    @Published public var recordClicksByDefault: Bool {
        didSet { defaults.set(recordClicksByDefault, forKey: keyPrefix + "recordClicksByDefault") }
    }
    @Published public var recordKeystrokesByDefault: Bool {
        didSet { defaults.set(recordKeystrokesByDefault, forKey: keyPrefix + "recordKeystrokesByDefault") }
    }
    @Published public var screenshotRetentionDays: Int {
        didSet { defaults.set(screenshotRetentionDays, forKey: keyPrefix + "screenshotRetentionDays") }
    }
    @Published public var videoRawSlimDays: Int {
        didSet { defaults.set(videoRawSlimDays, forKey: keyPrefix + "videoRawSlimDays") }
    }
    @Published public var videoQuotaGB: Double {
        didSet { defaults.set(videoQuotaGB, forKey: keyPrefix + "videoQuotaGB") }
    }
    @Published public var lastCaptureRect: CGRect? {
        didSet { saveCodable(lastCaptureRect, key: "lastCaptureRect") }
    }
    @Published public var savedColorSwatches: [RGBAColor] {
        didSet { saveCodable(savedColorSwatches, key: "savedColorSwatches") }
    }
    @Published public var brandPresets: [BrandPreset] {
        didSet { saveCodable(brandPresets, key: "brandPresets") }
    }
    @Published public var translationEngine: String {
        didSet { defaults.set(translationEngine, forKey: keyPrefix + "translationEngine") }
    }
    @Published public var translationTargetLanguage: String {
        didSet { defaults.set(translationTargetLanguage, forKey: keyPrefix + "translationTargetLanguage") }
    }
    @Published public var translationOpenAIBaseURL: String {
        didSet { defaults.set(translationOpenAIBaseURL, forKey: keyPrefix + "translationOpenAIBaseURL") }
    }
    @Published public var translationOpenAIModel: String {
        didSet { defaults.set(translationOpenAIModel, forKey: keyPrefix + "translationOpenAIModel") }
    }
    @Published public var postCaptureImageAction: PostCaptureImageAction {
        didSet { defaults.set(postCaptureImageAction.rawValue, forKey: keyPrefix + "postCaptureImageAction") }
    }
    @Published public var showAllInOneBottomBar: Bool {
        didSet { defaults.set(showAllInOneBottomBar, forKey: keyPrefix + "showAllInOneBottomBar") }
    }
    @Published public var autoCheckUpdatesEnabled: Bool {
        didSet { defaults.set(autoCheckUpdatesEnabled, forKey: keyPrefix + "autoCheckUpdatesEnabled") }
    }
    @Published public var skippedUpdateVersion: String {
        didSet { defaults.set(skippedUpdateVersion, forKey: keyPrefix + "skippedUpdateVersion") }
    }
    @Published public var lastUpdateCheckTimestamp: Double {
        didSet { defaults.set(lastUpdateCheckTimestamp, forKey: keyPrefix + "lastUpdateCheckTimestamp") }
    }
    @Published public private(set) var launchAtLoginCached: Bool = false

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let picturesURL = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures")
        let defaultExportDir = picturesURL.appendingPathComponent("LShot").path

        self.autoCopyToClipboard = defaults.object(forKey: keyPrefix + "autoCopyToClipboard") as? Bool ?? true
        self.autoSaveToFolder = defaults.object(forKey: keyPrefix + "autoSaveToFolder") as? Bool ?? false
        self.exportFolderPath = defaults.string(forKey: keyPrefix + "exportFolderPath") ?? defaultExportDir
        self.filenameTemplate = defaults.string(forKey: keyPrefix + "filenameTemplate") ?? "LShot {yyyy}-{MM}-{dd} at {HH}.{mm}.{ss}_{app}"
        self.keepRetina2x = defaults.object(forKey: keyPrefix + "keepRetina2x") as? Bool ?? true
        self.defaultImageFormat = ExportImageFormat(rawValue: defaults.string(forKey: keyPrefix + "defaultImageFormat") ?? "") ?? .png
        self.jpegQuality = defaults.object(forKey: keyPrefix + "jpegQuality") as? Double ?? 0.90
        self.playSoundEffects = defaults.object(forKey: keyPrefix + "playSoundEffects") as? Bool ?? true
        self.showCrosshair = defaults.object(forKey: keyPrefix + "showCrosshair") as? Bool ?? true
        self.showMagnifier = defaults.object(forKey: keyPrefix + "showMagnifier") as? Bool ?? true
        self.includeCursorInScreenshots = defaults.object(forKey: keyPrefix + "includeCursorInScreenshots") as? Bool ?? false
        self.selfTimerSeconds = defaults.object(forKey: keyPrefix + "selfTimerSeconds") as? Int ?? 5
        self.quickAccessAutoDismissSeconds = defaults.object(forKey: keyPrefix + "quickAccessAutoDismissSeconds") as? Double ?? 0
        self.quickAccessCorner = OverlayCorner(rawValue: defaults.string(forKey: keyPrefix + "quickAccessCorner") ?? "") ?? .bottomLeft
        self.quickAccessCardWidth = defaults.object(forKey: keyPrefix + "quickAccessCardWidth") as? Double ?? 200.0
        self.closeOverlayAfterDragging = defaults.object(forKey: keyPrefix + "closeOverlayAfterDragging") as? Bool ?? true
        self.freezeScreenDuringCapture = defaults.object(forKey: keyPrefix + "freezeScreenDuringCapture") as? Bool ?? true
        self.add1pxScreenshotBorder = defaults.object(forKey: keyPrefix + "add1pxScreenshotBorder") as? Bool ?? false
        self.drawShadowOnAnnotations = defaults.object(forKey: keyPrefix + "drawShadowOnAnnotations") as? Bool ?? true
        self.desktopHideMode = DesktopHideMode(rawValue: defaults.string(forKey: keyPrefix + "desktopHideMode") ?? "") ?? .off
        self.desktopMaskFillSource = DesktopMaskFillSource(rawValue: defaults.string(forKey: keyPrefix + "desktopMaskFillSource") ?? "") ?? .systemWallpaper
        self.desktopMaskSolidColor = Self.loadCodable(from: defaults, key: keyPrefix + "desktopMaskSolidColor") ?? RGBAColor(r: 0.11, g: 0.12, b: 0.15)
        self.desktopMaskCustomImagePath = defaults.string(forKey: keyPrefix + "desktopMaskCustomImagePath")
        self.recordingFrameRate = defaults.object(forKey: keyPrefix + "recordingFrameRate") as? Int ?? 60
        self.recordSystemAudioByDefault = defaults.object(forKey: keyPrefix + "recordSystemAudioByDefault") as? Bool ?? true
        self.recordMicByDefault = defaults.object(forKey: keyPrefix + "recordMicByDefault") as? Bool ?? false
        self.recordClicksByDefault = defaults.object(forKey: keyPrefix + "recordClicksByDefault") as? Bool ?? true
        self.recordKeystrokesByDefault = defaults.object(forKey: keyPrefix + "recordKeystrokesByDefault") as? Bool ?? true
        self.screenshotRetentionDays = defaults.object(forKey: keyPrefix + "screenshotRetentionDays") as? Int ?? 30
        self.videoRawSlimDays = defaults.object(forKey: keyPrefix + "videoRawSlimDays") as? Int ?? 7
        self.videoQuotaGB = defaults.object(forKey: keyPrefix + "videoQuotaGB") as? Double ?? 15.0
        self.lastCaptureRect = Self.loadCodable(from: defaults, key: keyPrefix + "lastCaptureRect")
        self.savedColorSwatches = Self.loadCodable(from: defaults, key: keyPrefix + "savedColorSwatches")
            ?? [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .white, .black]
        self.brandPresets = Self.loadCodable(from: defaults, key: keyPrefix + "brandPresets")
            ?? BrandPreset.defaultPresets
        self.translationEngine = defaults.string(forKey: keyPrefix + "translationEngine") ?? "appleOffline"
        self.translationTargetLanguage = defaults.string(forKey: keyPrefix + "translationTargetLanguage") ?? ""
        self.translationOpenAIBaseURL = defaults.string(forKey: keyPrefix + "translationOpenAIBaseURL") ?? "https://api.openai.com/v1"
        self.translationOpenAIModel = defaults.string(forKey: keyPrefix + "translationOpenAIModel") ?? "gpt-4o-mini"
        self.postCaptureImageAction = PostCaptureImageAction(
            rawValue: defaults.string(forKey: keyPrefix + "postCaptureImageAction") ?? ""
        ) ?? .showQuickAccess
        self.showAllInOneBottomBar = defaults.object(forKey: keyPrefix + "showAllInOneBottomBar") as? Bool ?? true
        self.autoCheckUpdatesEnabled = defaults.object(forKey: keyPrefix + "autoCheckUpdatesEnabled") as? Bool ?? true
        self.skippedUpdateVersion = defaults.string(forKey: keyPrefix + "skippedUpdateVersion") ?? ""
        self.lastUpdateCheckTimestamp = defaults.object(forKey: keyPrefix + "lastUpdateCheckTimestamp") as? Double ?? 0

        let migratedWidthKey = keyPrefix + "quickAccessCardWidthDefaultV2Migrated"
        if !defaults.bool(forKey: migratedWidthKey) {
            if let storedWidth = defaults.object(forKey: keyPrefix + "quickAccessCardWidth") as? Double,
               abs(storedWidth - 248.0) < 0.5 {
                self.quickAccessCardWidth = 200.0
            }
            defaults.set(true, forKey: migratedWidthKey)
        }

        if defaults === UserDefaults.standard {
            refreshLaunchAtLoginStatusAsync()
        }
    }

    /// Cached non-blocking Launch-at-Login state (never performs synchronous `SMAppService` XPC on the main render thread).
    public var launchAtLoginEnabled: Bool {
        get { launchAtLoginCached }
        set { setLaunchAtLogin(newValue) }
    }

    public func refreshLaunchAtLoginStatusAsync() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        Task.detached(priority: .utility) {
            let enabled = (SMAppService.mainApp.status == .enabled)
            await MainActor.run { [weak self] in
                guard let self, self.launchAtLoginCached != enabled else { return }
                self.launchAtLoginCached = enabled
            }
        }
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginCached = enabled
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        Task.detached(priority: .utility) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try await SMAppService.mainApp.unregister()
                }
            } catch {
                let actual = (SMAppService.mainApp.status == .enabled)
                await MainActor.run { [weak self] in
                    self?.launchAtLoginCached = actual
                }
            }
        }
    }

    private func saveCodable<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: keyPrefix + key)
        }
    }

    private static func loadCodable<T: Decodable>(from defaults: UserDefaults, key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

/// Formats output filenames using template variables (`{yyyy}`, `{MM}`, `{dd}`, `{HH}`, `{mm}`, `{ss}`, `{app}`, `{type}`)
/// and optional `@2x` Retina suffix.
public enum FilenameTemplateEngine {
    public static func formatFilename(
        template: String,
        date: Date = Date(),
        appName: String? = nil,
        kind: CaptureKind,
        backingScale: Double = 2.0,
        keepRetina2xTag: Bool = true,
        fileExtension: String
    ) -> String {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let yyyy = String(format: "%04d", comps.year ?? 2026)
        let mm = String(format: "%02d", comps.month ?? 1)
        let dd = String(format: "%02d", comps.day ?? 1)
        let hh = String(format: "%02d", comps.hour ?? 0)
        let min = String(format: "%02d", comps.minute ?? 0)
        let ss = String(format: "%02d", comps.second ?? 0)

        let sanitizedApp = sanitizeToken(appName ?? "Desktop")
        let result = template
            .replacingOccurrences(of: "{yyyy}", with: yyyy)
            .replacingOccurrences(of: "{MM}", with: mm)
            .replacingOccurrences(of: "{dd}", with: dd)
            .replacingOccurrences(of: "{HH}", with: hh)
            .replacingOccurrences(of: "{mm}", with: min)
            .replacingOccurrences(of: "{ss}", with: ss)
            .replacingOccurrences(of: "{date}", with: "\(yyyy)-\(mm)-\(dd)")
            .replacingOccurrences(of: "{time}", with: "\(hh).\(min).\(ss)")
            .replacingOccurrences(of: "{app}", with: sanitizedApp)
            .replacingOccurrences(of: "{type}", with: kind.rawValue)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_- ."))

        let base = result.isEmpty ? "LShot \(yyyy)-\(mm)-\(dd) at \(hh).\(min).\(ss)" : result
        let retinaSuffix = (keepRetina2xTag && backingScale >= 1.9 && !kind.isVideoOrGIF && fileExtension.lowercased() != "pdf") ? "@2x" : ""
        return "\(base)\(retinaSuffix).\(fileExtension)"
    }

    private static func sanitizeToken(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Screen" : cleaned
    }
}

/// Zero-dependency native macOS acoustic feedback player.
@MainActor
public enum SoundEffectsPlayer {
    public enum Cue {
        case shutter
        case timerTick
        case ocrCopied
        case recordStart
        case recordStop
    }

    public static func play(_ cue: Cue) {
        guard AppSettings.shared.playSoundEffects else { return }
        let soundName: String
        switch cue {
        case .shutter: soundName = "Grab"
        case .timerTick: soundName = "Tink"
        case .ocrCopied: soundName = "Glass"
        case .recordStart: soundName = "Pop"
        case .recordStop: soundName = "Hero"
        }
        if let sound = NSSound(named: NSSound.Name(soundName)) {
            sound.play()
        } else {
            NSSound.beep()
        }
    }
}
