import Foundation
import Combine
import AppKit

public extension Notification.Name {
    static let lshotLanguageDidChange = Notification.Name("com.lshot.app.languageDidChange")
}

/// Strongly-typed exhaustive localization keys across the entire LShot application (M1 ~ M5).
/// Direct hardcoded UI literals or static `NSLocalizedString` calls are prohibited.
public enum L10nKey: String, CaseIterable, Sendable {
    // MARK: - App & Menu Bar
    case appName
    case menuAllInOne
    case menuCaptureArea
    case menuCapturePreviousArea
    case menuCaptureWindow
    case menuCaptureFullscreen
    case menuSelfTimer
    case menuScrollingCapture
    case menuRecordScreen
    case menuRecordGIF
    case menuCaptureTextOCR
    case menuPinFromClipboard
    case menuAnnotateFromClipboard
    case menuOpenFromFile
    case menuCaptureHistory
    case menuRestoreRecentlyClosed
    case menuHideDesktopIcons
    case menuShowDesktopIcons
    case menuSettings
    case menuPermissions
    case menuAbout
    case menuQuit

    // MARK: - Common Actions & States
    case actionCopy
    case actionSave
    case actionSaveAs
    case actionExport
    case actionAnnotate
    case actionOpenStudio
    case actionPin
    case actionOCR
    case actionShare
    case actionDelete
    case actionCancel
    case actionConfirm
    case actionClose
    case actionCloseAll
    case actionSaveAll
    case actionDone
    case actionReset
    case actionApply
    case actionUndo
    case actionRedo
    case actionClear
    case actionEnable
    case actionDisable
    case actionOpenSystemSettings
    case actionOpenShortcutSettings
    case statusCopiedToClipboard
    case statusSavedToFile
    case statusReady
    case statusProcessing
    case statusExporting

    // MARK: - Capture HUD & Magnifier
    case hudModeArea
    case hudModeWindow
    case hudModeFullscreen
    case hudModeScrolling
    case hudModeRecord
    case hudModeOCR
    case hudModeTimer
    case hudIncludeCursor
    case hudHideDesktop
    case hudAspectFree
    case hudAspectSquare
    case hudSelectionHint
    case hudWindowHint
    case hudColorCopiedFormat
    case timerCountdownFormat
    case timerSecondsFormat

    // MARK: - Quick Access & Pin
    case quickAccessStackCountFormat
    case quickAccessDragHint
    case pinOpacityLabel
    case pinLockClickThrough
    case pinUnlockHint
    case pinAlwaysOnTop
    case pinToggleShadow

    // MARK: - Shortcut Conflict Alert (ADR-12)
    case conflictBadgeLabel
    case conflictAlertTitle
    case conflictAlertMessageSystemFormat
    case conflictAlertMessageAppFormat
    case conflictSourceSystemScreenshot
    case conflictSourceThirdPartyApp
    case shortcutUnbound
    case shortcutRecordingPrompt

    // MARK: - Annotate & Background Workbench
    case windowTitleAnnotate
    case toolSelect
    case toolCropExpand
    case toolResize
    case toolRotateLeft
    case toolRotateRight
    case toolFlipHorizontal
    case toolFlipVertical
    case toolArrow
    case toolCurvedArrow
    case toolDoubleArrow
    case toolRectangle
    case toolFilledRectangle
    case toolEllipse
    case toolLine
    case toolPen
    case toolHighlighter
    case toolStepCounter
    case toolText
    case toolRedactBlur
    case toolRedactPixelate
    case toolRedactSolid
    case toolSmartAutoRedact
    case toolSpotlight
    case toolLoupe
    case toolStickerImage
    case toolBackground
    case annotateStrokeWidth
    case annotateFontSize
    case annotateColorPicker
    case annotateSavedSwatches
    case annotateAddSwatch
    case smartRedactFoundFormat
    case smartRedactNoneFound
    case smartRedactApplyAll

    // MARK: - Background Tool & Export
    case bgWindowModeOriginal
    case bgWindowModeTransparent
    case bgWindowModeStyled
    case bgTypeGradient
    case bgTypeSolid
    case bgTypeCustomImage
    case bgChooseImage
    case bgPadding
    case bgCornerRadius
    case bgShadowIntensity
    case bgAutoBalanceInset
    case bgAspectRatio
    case bgRatioAuto
    case bgBrandPresets
    case bgSavePreset
    case bgPresetDefaultOcean
    case bgPresetDefaultSunset
    case bgPresetDefaultForest
    case bgPresetDefaultNoir
    case exportFormatLabel
    case exportJPEGQuality
    case exportEstimatedSizeFormat
    case exportSaveProjectBundle

    // MARK: - Scrolling Capture
    case windowTitleScrolling
    case scrollDirectionVertical
    case scrollDirectionHorizontal
    case scrollStartAuto
    case scrollStopAuto
    case scrollManualModeHint
    case scrollSpeedLabel
    case scrollWarningTooFast
    case scrollStickyRemovedBadge
    case scrollExportSingleImage
    case scrollExportMultiPagePDF
    case scrollPrintMultiPage

    // MARK: - OCR & QR Intelligence
    case ocrCopiedToastTitle
    case ocrCharactersCountFormat
    case ocrModeSmartParagraph
    case ocrModeKeepLineBreaks
    case ocrModeTableTSV
    case ocrQRDetectedFormat
    case ocrOpenLink
    case ocrCopyLink
    case ocrEmptyResult

    // MARK: - Screen Recording
    case windowTitleRecordSetup
    case recTargetArea
    case recTargetWindow
    case recTargetFullscreen
    case recSystemAudio
    case recMicrophone
    case recNoMicrophone
    case recWebcam
    case recNoWebcam
    case recShowClicks
    case recShowKeystrokes
    case recFrameRate
    case recStartButton
    case recPauseButton
    case recResumeButton
    case recStopButton
    case recDrawPenToggle
    case recExportQuickMP4
    case recExportQuickGIF

    // MARK: - Studio Mode Video Editor
    case windowTitleStudio
    case studioSmartZoomTrack
    case studioAutoGenerateZooms
    case studioAddZoomBlock
    case studioZoomFollowCursor
    case studioZoomManualFrame
    case studioZoomScale
    case studioCursorSection
    case studioCursorScale
    case studioCursorSmoothing
    case studioCursorAutoHide
    case studioClickRipple
    case studioMotionBlur
    case studioBlurOff
    case studioBlurSubtle
    case studioBlurBalanced
    case studioBlurCinematic
    case studioWebcamSection
    case studioWebcamShapeCircle
    case studioWebcamShapeSquircle
    case studioWebcamAutoDuck
    case studioKeystrokesSection
    case studioAudioMixer
    case studioSystemVolume
    case studioMicVolume
    case studioTimelineTrim
    case studioTimelineSplitCut
    case studioTimelineSpeed
    case studioExportVideo
    case studioExportGIF

    // MARK: - Capture History
    case windowTitleHistory
    case historyFilterAll
    case historyFilterScreenshots
    case historyFilterScrolling
    case historyFilterRecordings
    case historyFilterGIFs
    case historyFilterStarred
    case historySearchPlaceholder
    case historyEmptyState
    case historyStarItem
    case historyUnstarItem
    case historyReopenLayers
    case historyStorageSummaryFormat

    // MARK: - Settings & Permissions
    case windowTitleSettings
    case settingsTabGeneral
    case settingsTabShortcuts
    case settingsTabCapture
    case settingsTabOverlayPin
    case settingsTabAnnotate
    case settingsTabRecording
    case settingsTabStorage
    case settingsTabPermissions
    case settingsLanguageLabel
    case settingsLanguageInstantNote
    case settingsLaunchAtLogin
    case settingsPlaySounds
    case settingsAutoCopyClipboard
    case settingsAutoSaveFiles
    case settingsSaveFolder
    case settingsChooseFolder
    case settingsFilenameTemplate
    case settingsRetinaScale2x
    case settingsHideDesktopMode
    case settingsHideDesktopOff
    case settingsHideDesktopPersistent
    case settingsHideDesktopDuringCapture
    case settingsHideDesktopFill
    case settingsHideDesktopFillSystem
    case settingsHideDesktopFillSolid
    case settingsHideDesktopFillCustom
    case settingsHistoryRetentionDays
    case settingsVideoRawSlimDays
    case settingsVideoQuotaGB
    case settingsRunCleanupNow
    case permScreenRecordingTitle
    case permScreenRecordingDesc
    case permAccessibilityTitle
    case permAccessibilityDesc
    case permMicrophoneTitle
    case permCameraTitle
    case permGranted
    case permNotGranted
    case permRequestAccess
    case aboutOfflinePrivacyBadge
    case aboutVersionFormat

    // MARK: - V2 Native UX & Visual Polish Additions (ADR-16 ~ ADR-20)
    case settingsSwitchingLanguageLock
    case settingsTabWallpaper
    case settingsTabQuickAccess
    case settingsQuickAccessCorner
    case cornerBottomLeft
    case cornerBottomRight
    case cornerTopLeft
    case cornerTopRight
    case settingsQuickAccessSize
    case settingsQuickAccessAutoDismiss
    case settingsCloseAfterDragging
    case settingsFreezeScreen
    case settingsAdd1pxBorder
    case settingsDrawObjectShadow

    case arrowStyleTapered
    case arrowStyleClassic
    case arrowStyleCurved
    case arrowStyleDouble
    case lineStyleSolid
    case lineStyleDashed
    case lineStyleDotted
    case shapeStyleOutline
    case shapeStyleFilled
    case shapeStyleHighlight
    case redactStylePixelate
    case redactStyleSecurePixelate
    case redactStyleSmoothBlur
    case redactStyleSecureBlur
    case redactStyleSolid
    case redactIntensityLabel
    case spotlightDimLabel
    case loupeMagnificationLabel
    case counterStyleNumbers
    case counterStyleLetters
    case counterSizeLabel
    case textStylePill
    case textStyleTranslucent
    case textStyleOutlined
    case textStylePlain
    case textEditPromptTitle
    case annotateObjectShadow
    case actionDuplicate

    case quickAccessMoreActions
    case hudAllInOneConfirmCapture
    case hudCustomSizePrompt
    case hudOmitShadowBadge
    case menuBarStopRecordingTooltip

    // MARK: - First-Launch Permission Onboarding
    case onboardingWindowTitle
    case onboardingWelcomeTitle
    case onboardingWelcomeSubtitle
    case onboardingGetStarted
    case onboardingStepFormat
    case onboardingRequiredBadge
    case onboardingOptionalBadge
    case onboardingGrantAccess
    case onboardingSkip
    case onboardingBack
    case onboardingNext
    case onboardingGranted
    case onboardingWaitingForGrant
    case onboardingRestartHint
    case onboardingRestartApp
    case permInputMonitoringTitle
    case permInputMonitoringDesc
    case permMicrophoneDesc
    case permCameraDesc
    case onboardingMockPrivacySecurity
    case onboardingMockMicPrompt
    case onboardingMockCameraPrompt
    case onboardingMockAllow
    case onboardingMockDontAllow
    case onboardingDoneTitle
    case onboardingDoneSubtitle
    case onboardingSkippedStatus
    case onboardingStartUsing
    case zoomIn
    case zoomOut
    case zoomFitWindow
    case zoomFitWidth
    case zoomActualSize
    case counterReset
    case permDeniedAlertTitleFormat
    case permDeniedAlertBody
    case permOpenSystemSettings

    // MARK: - Capture & Translate
    case hudModeTranslate
    case menuCaptureTranslate
    case actionTranslate
    case settingsTabTranslate
    case translateEngineLabel
    case translateEngineApple
    case translateEngineDeepL
    case translateEngineGoogle
    case translateEngineBaidu
    case translateEngineTencent
    case translateEngineOpenAI
    case translateTargetLangLabel
    case translateTargetAuto
    case translatePrivacyNote
    case translateAPIKeyLabel
    case translateAppIDLabel
    case translateSecretKeyLabel
    case translateSecretIDLabel
    case translateBaseURLLabel
    case translateModelLabel
    case translateTestConnection
    case translateTestSuccess
    case translateTestFailedFormat
    case translateStatusRecognizing
    case translateStatusTranslating
    case translateNoTextFound
    case translateShowOriginal
    case translateCopyTranslation
    case translateCopyOriginal
    case translateCopyImage
    case translateSaveImage
    case translatePinImage
    case translateCopiedToast
    case translateUseAppleOffline
    case translateErrorFormat
    case translateMissingKeyFormat
    case translateHoldSpaceHint

    // MARK: - All-in-One Mode Confirm & Persistent OCR Text Window
    case hudConfirmScrolling
    case hudConfirmRecord
    case hudConfirmOCR
    case hudConfirmTranslate
    case ocrCopyAllAndClose
    case ocrTranslateButton
    case ocrShowingTranslationBadge
    case hudModePreviousArea

    // MARK: - Post-Capture Action & All-in-One Settings
    case settingsAfterCaptureLabel
    case settingsAfterCaptureQuickAccess
    case settingsAfterCaptureAnnotate
    case settingsAllInOneSectionTitle
    case settingsAllInOneShowBottomBar
    case settingsAllInOneHideBottomBarHint
    case actionCopyToClipboard

    // MARK: - GitHub Software Update
    case menuCheckForUpdates
    case settingsUpdateSectionTitle
    case settingsAutoCheckUpdates
    case settingsAutoCheckUpdatesHint
    case settingsCheckForUpdatesButton
    case settingsCheckingForUpdates
    case settingsLastCheckedFormat
    case updateWindowTitle
    case updateAvailableTitleFormat
    case updateVersionComparisonFormat
    case updateReleaseNotesHeader
    case updateReleaseNotesEmpty
    case updateActionUpdateNow
    case updateActionRemindLater
    case updateActionSkipVersion
    case updateActionViewOnGitHub
    case updateUpToDateTitle
    case updateUpToDateMessageFormat
    case updateCheckFailedTitle
    case updateCheckFailedMessageFormat
    case updatePermPromptTitle
    case updatePermPromptMessageFormat
    case updatePermPromptAuthorize
    case updatePermCancelledMessage
    case updateStatusAuthorizing
    case updateStatusDownloadingFormat
    case updateStatusVerifying
    case updateStatusInstalling
    case updateErrorChecksumMismatch
    case updateErrorInstallFailedFormat
}

/// Reactive zero-restart 12-language localization engine.
/// Changing `currentLanguage` immediately updates every SwiftUI view (`@Observable`) and fires
/// `.lshotLanguageDidChange` so all AppKit `NSMenu`, `NSWindow`, `NSPanel`, tooltips, and alerts hot-reload in <50ms.
@MainActor
public final class LocalizationManager: ObservableObject {
    public static let shared = LocalizationManager()

    private static let userDefaultsKey = "com.lshot.settings.selectedLanguage"

    @Published public var currentLanguage: SupportedLanguage {
        didSet {
            guard oldValue != currentLanguage else { return }
            persistAndBroadcastLanguageChange()
        }
    }

    /// Monotonically incremented revision so SwiftUI views observing `LocalizationManager` always re-render.
    @Published public private(set) var revision: Int = 0

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard, preferredLanguages: [String] = Locale.preferredLanguages) {
        self.defaults = defaults
        if let savedRaw = defaults.string(forKey: Self.userDefaultsKey),
           let savedLang = SupportedLanguage.resolveIdentifier(savedRaw) {
            self.currentLanguage = savedLang
        } else {
            let matched = SupportedLanguage.matchSystemLanguage(from: preferredLanguages)
            self.currentLanguage = matched
            defaults.set(matched.rawValue, forKey: Self.userDefaultsKey)
        }
        defaults.set([self.currentLanguage.rawValue], forKey: "AppleLanguages")
    }

    /// Switches active language immediately across the entire process without app restart.
    public func setLanguage(_ language: SupportedLanguage) {
        self.currentLanguage = language
    }

    /// Primary localized lookup for plain keys.
    public func tr(_ key: L10nKey) -> String {
        _ = revision
        return Self.rawString(for: key, language: currentLanguage)
    }

    /// Formatted localized lookup supporting `String(format:locale:arguments:)`.
    public func tr(_ key: L10nKey, _ args: CVarArg...) -> String {
        _ = revision
        let template = Self.rawString(for: key, language: currentLanguage)
        guard !args.isEmpty else { return template }
        return String(format: template, locale: currentLanguage.locale, arguments: args)
    }

    /// Localized relative timestamp (e.g., "3 minutes ago" / "3 分钟前" / "3分前") respecting `currentLanguage`.
    public func relativeDateString(for date: Date, relativeTo reference: Date = Date()) -> String {
        _ = revision
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = currentLanguage.locale
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: reference)
    }

    /// Non-isolated pure catalog lookup used by unit tests and background formatters.
    public nonisolated static func rawString(for key: L10nKey, language: SupportedLanguage) -> String {
        if let table = LocalizationCatalogs.table(for: language),
           let value = table[key],
           !value.isEmpty {
            return value
        }
        if let fallback = LocalizationCatalogs.english[key], !fallback.isEmpty {
            return fallback
        }
        return key.rawValue
    }

    private func persistAndBroadcastLanguageChange() {
        revision &+= 1
        defaults.set(currentLanguage.rawValue, forKey: Self.userDefaultsKey)
        defaults.set([currentLanguage.rawValue], forKey: "AppleLanguages")
        NotificationCenter.default.post(
            name: .lshotLanguageDidChange,
            object: self,
            userInfo: ["language": currentLanguage.rawValue]
        )
    }
}

/// Global convenience accessor on `@MainActor`.
@MainActor
public func L10n(_ key: L10nKey) -> String {
    LocalizationManager.shared.tr(key)
}

@MainActor
public func L10nFormat(_ key: L10nKey, _ args: CVarArg...) -> String {
    let template = LocalizationManager.shared.tr(key)
    return String(format: template, locale: LocalizationManager.shared.currentLanguage.locale, arguments: args)
}
