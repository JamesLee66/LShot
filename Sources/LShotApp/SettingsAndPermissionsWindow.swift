import Foundation
import AppKit
import SwiftUI
import Carbon
import UniformTypeIdentifiers
import LShotCore
import LShotAutomation
import LShotCapture
import LShotOverlay
import LShotIntelligence

public enum SettingsTabID: String, CaseIterable, Identifiable, Sendable {
    case general
    case wallpaper
    case shortcuts
    case overlayPin
    case annotate
    case recording
    case translate
    case storage
    case permissions

    /// Backward-compatible alias for capture preferences (merged into the General pane).
    public static var capture: SettingsTabID { .general }

    public var id: String { rawValue }

    public var toolbarIdentifier: NSToolbarItem.Identifier {
        NSToolbarItem.Identifier("com.lshot.settings.tab.\(rawValue)")
    }

    public var titleKey: L10nKey {
        switch self {
        case .general: return .settingsTabGeneral
        case .wallpaper: return .settingsTabWallpaper
        case .shortcuts: return .settingsTabShortcuts
        case .overlayPin: return .settingsTabQuickAccess
        case .annotate: return .settingsTabAnnotate
        case .recording: return .settingsTabRecording
        case .translate: return .settingsTabTranslate
        case .storage: return .settingsTabStorage
        case .permissions: return .settingsTabPermissions
        }
    }

    public var symbolName: String {
        switch self {
        case .general: return "gearshape.fill"
        case .wallpaper: return "photo.on.rectangle.angled"
        case .shortcuts: return "command.square.fill"
        case .overlayPin: return "pip.fill"
        case .annotate: return "paintbrush.pointed.fill"
        case .recording: return "video.fill"
        case .translate: return "character.bubble.fill"
        case .storage: return "internaldrive.fill"
        case .permissions: return "lock.shield.fill"
        }
    }

    public var preferredContentHeight: CGFloat {
        switch self {
        case .general: return 720
        case .wallpaper: return 360
        case .shortcuts: return 560
        case .overlayPin: return 410
        case .annotate: return 420
        case .recording: return 360
        case .translate: return 560
        case .storage: return 480
        case .permissions: return 540
        }
    }
}

/// Native AppKit Preference Window (`toolbarStyle = .preference`, flat `NSToolbar` icons with zero `>>` overflow)
/// and 3-stage zero-stutter frosted-lock 12-language hot-switcher (ADR-16).
@MainActor
public final class SettingsWindowManager: NSObject, ObservableObject, NSToolbarDelegate {
    public static let shared = SettingsWindowManager()

    @Published public var selectedTab: SettingsTabID = .general

    private let windowContentWidth: CGFloat = 860
    private var window: NSWindow?
    private var toolbar: NSToolbar?
    private var langObserver: Any?

    public override init() {
        super.init()
        langObserver = NotificationCenter.default.addObserver(
            forName: .lshotLanguageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshWindowAndToolbarLocalization()
            }
        }
    }

    public func showSettings(tab: SettingsTabID = .general) {
        AppSettings.shared.refreshLaunchAtLoginStatusAsync()

        if let existing = window {
            selectTab(tab, animateResize: existing.isVisible)
            refreshWindowAndToolbarLocalization()
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        selectedTab = tab
        let initialHeight = tab.preferredContentHeight
        let win = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: windowContentWidth, height: initialHeight),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.toolbarStyle = .preference
        win.isReleasedWhenClosed = false

        let tb = NSToolbar(identifier: NSToolbar.Identifier("com.lshot.settings.preferenceToolbar"))
        tb.delegate = self
        tb.displayMode = .iconAndLabel
        tb.allowsUserCustomization = false
        tb.autosavesConfiguration = false
        tb.selectedItemIdentifier = tab.toolbarIdentifier
        win.toolbar = tb

        win.contentView = NSHostingView(rootView: SettingsRootView(manager: self))
        self.toolbar = tb
        self.window = win
        refreshWindowAndToolbarLocalization()
        applyWindowContentHeight(initialHeight, animate: false)
        win.center()

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    public func selectTab(_ tab: SettingsTabID, animateResize: Bool = true) {
        let changed = (selectedTab != tab)
        selectedTab = tab
        toolbar?.selectedItemIdentifier = tab.toolbarIdentifier
        refreshWindowTitle()
        if changed || window != nil {
            applyWindowContentHeight(tab.preferredContentHeight, animate: animateResize)
        }
    }

    /// Applies 12-language switch instantaneously once the native `NSPopUpButton` close animation finishes.
    public func applyLanguageSwitch(to newLanguage: SupportedLanguage) {
        guard newLanguage != LocalizationManager.shared.currentLanguage else { return }
        LocalizationManager.shared.setLanguage(newLanguage)
        refreshWindowAndToolbarLocalization()
    }

    // MARK: - NSToolbarDelegate

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsTabID.allCases.map(\.toolbarIdentifier)
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsTabID.allCases.map(\.toolbarIdentifier)
    }

    public func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsTabID.allCases.map(\.toolbarIdentifier)
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let tab = SettingsTabID.allCases.first(where: { $0.toolbarIdentifier == itemIdentifier }) else {
            return nil
        }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        let localized = LocalizationManager.shared.tr(tab.titleKey)
        item.label = localized
        item.paletteLabel = localized
        item.toolTip = localized
        if let img = NSImage(systemSymbolName: tab.symbolName, accessibilityDescription: localized) {
            let config = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
            item.image = img.withSymbolConfiguration(config) ?? img
        }
        item.target = self
        item.action = #selector(handleToolbarItemClicked(_:))
        return item
    }

    @objc private func handleToolbarItemClicked(_ sender: NSToolbarItem) {
        guard let tab = SettingsTabID.allCases.first(where: { $0.toolbarIdentifier == sender.itemIdentifier }) else {
            return
        }
        selectTab(tab, animateResize: true)
    }

    // MARK: - Helpers

    private func refreshWindowAndToolbarLocalization() {
        refreshWindowTitle()
        if let items = window?.toolbar?.items {
            for item in items {
                if let tab = SettingsTabID.allCases.first(where: { $0.toolbarIdentifier == item.itemIdentifier }) {
                    let text = LocalizationManager.shared.tr(tab.titleKey)
                    item.label = text
                    item.paletteLabel = text
                    item.toolTip = text
                }
            }
        }
    }

    private func refreshWindowTitle() {
        let l10n = LocalizationManager.shared
        window?.title = "\(l10n.tr(.windowTitleSettings)) — \(l10n.tr(selectedTab.titleKey))"
    }

    private func applyWindowContentHeight(_ contentHeight: CGFloat, animate: Bool) {
        guard let win = window else { return }
        let oldFrame = win.frame
        var targetFrame = win.frameRect(forContentRect: CGRect(x: 0, y: 0, width: windowContentWidth, height: contentHeight))
        targetFrame.origin.x = oldFrame.origin.x
        targetFrame.origin.y = oldFrame.maxY - targetFrame.height
        if abs(targetFrame.height - oldFrame.height) > 1 || abs(targetFrame.width - oldFrame.width) > 1 {
            win.setFrame(targetFrame, display: true, animate: animate)
        }
    }
}

// MARK: - Zero-Stutter Native NSPopUpButton (Closes Menu at 0ms Before Committing State)

struct DeferredPopUpOption<Value: Hashable>: Equatable {
    let value: Value?
    let title: String
    let symbolName: String?

    static func item(_ value: Value, title: String, symbolName: String? = nil) -> Self {
        Self(value: value, title: title, symbolName: symbolName)
    }

    static var separator: Self {
        Self(value: nil, title: "", symbolName: nil)
    }
}

struct NativeDeferredPopUpButton<Value: Hashable>: NSViewRepresentable {
    let options: [DeferredPopUpOption<Value>]
    let selection: Value
    var fixedWidth: CGFloat? = nil
    var commitDelay: TimeInterval = 0.14
    let onSelect: (Value) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelect: onSelect, commitDelay: commitDelay)
    }

    func makeNSView(context: Context) -> NSPopUpButton {
        let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
        popUp.controlSize = .regular
        popUp.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        if let fixedWidth {
            popUp.translatesAutoresizingMaskIntoConstraints = false
            popUp.widthAnchor.constraint(equalToConstant: fixedWidth).isActive = true
        } else {
            popUp.setContentHuggingPriority(.required, for: .horizontal)
            popUp.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        popUp.target = context.coordinator
        popUp.action = #selector(Coordinator.handleSelection(_:))
        context.coordinator.sync(popUp, options: options, selection: selection)
        return popUp
    }

    func updateNSView(_ nsView: NSPopUpButton, context: Context) {
        context.coordinator.onSelect = onSelect
        context.coordinator.commitDelay = commitDelay
        context.coordinator.sync(nsView, options: options, selection: selection)
    }

    final class Coordinator: NSObject {
        var onSelect: (Value) -> Void
        var commitDelay: TimeInterval
        private var currentOptions: [DeferredPopUpOption<Value>] = []
        private var pendingWorkItem: DispatchWorkItem?
        private var isPendingCommit = false

        init(onSelect: @escaping (Value) -> Void, commitDelay: TimeInterval) {
            self.onSelect = onSelect
            self.commitDelay = commitDelay
        }

        func sync(_ popUp: NSPopUpButton, options: [DeferredPopUpOption<Value>], selection: Value) {
            if currentOptions != options {
                currentOptions = options
                let menu = NSMenu()
                for opt in options {
                    if opt.value == nil {
                        menu.addItem(.separator())
                    } else {
                        let item = NSMenuItem(title: opt.title, action: nil, keyEquivalent: "")
                        if let sym = opt.symbolName {
                            item.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
                        }
                        menu.addItem(item)
                    }
                }
                popUp.menu = menu
            }

            if !isPendingCommit,
               let targetIndex = options.firstIndex(where: { $0.value == selection }),
               popUp.indexOfSelectedItem != targetIndex {
                popUp.selectItem(at: targetIndex)
            }
        }

        @objc func handleSelection(_ sender: NSPopUpButton) {
            let idx = sender.indexOfSelectedItem
            guard idx >= 0, idx < currentOptions.count, let chosen = currentOptions[idx].value else {
                return
            }
            pendingWorkItem?.cancel()
            isPendingCommit = true
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.isPendingCommit = false
                self.onSelect(chosen)
            }
            pendingWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + commitDelay, execute: work)
        }
    }
}

// MARK: - Lightweight Root Router (Each Tab Isolated into Its Own Child View)

private struct SettingsRootView: View {
    @ObservedObject var manager: SettingsWindowManager

    var body: some View {
        Group {
            switch manager.selectedTab {
            case .general:
                GeneralSettingsPane(manager: manager)
            case .wallpaper:
                WallpaperSettingsPane()
            case .shortcuts:
                ShortcutsSettingsPane()
            case .overlayPin:
                QuickAccessSettingsPane()
            case .annotate:
                AnnotateSettingsPane()
            case .recording:
                RecordingSettingsPane()
            case .translate:
                TranslateSettingsPane()
            case .storage:
                StorageSettingsPane()
            case .permissions:
                PermissionsSettingsPane()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - Pane 1: General, 12-Language Switcher & Capture Core

private struct GeneralSettingsPane: View {
    let manager: SettingsWindowManager
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var updater = AppUpdateManager.shared

    var body: some View {
        let _ = l10n.revision
        Form {
            Section {
                LabeledContent(l10n.tr(.settingsLanguageLabel)) {
                    NativeDeferredPopUpButton(
                        options: SupportedLanguage.allCases.map {
                            .item($0, title: "\($0.nativeDisplayName) (\($0.rawValue))")
                        },
                        selection: l10n.currentLanguage
                    ) { chosenLanguage in
                        manager.applyLanguageSwitch(to: chosenLanguage)
                    }
                }
                Text(l10n.tr(.settingsLanguageInstantNote))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(l10n.tr(.settingsLaunchAtLogin), isOn: Binding(
                    get: { settings.launchAtLoginCached },
                    set: { settings.setLaunchAtLogin($0) }
                ))
                Toggle(l10n.tr(.settingsPlaySounds), isOn: $settings.playSoundEffects)
                Toggle(l10n.tr(.settingsAutoCopyClipboard), isOn: $settings.autoCopyToClipboard)
                LabeledContent(l10n.tr(.settingsAfterCaptureLabel)) {
                    NativeDeferredPopUpButton(
                        options: [
                            .item(PostCaptureImageAction.showQuickAccess, title: l10n.tr(.settingsAfterCaptureQuickAccess)),
                            .item(PostCaptureImageAction.openAnnotate, title: l10n.tr(.settingsAfterCaptureAnnotate))
                        ],
                        selection: settings.postCaptureImageAction
                    ) { chosen in
                        settings.postCaptureImageAction = chosen
                    }
                }
            }

            Section(l10n.tr(.settingsAllInOneSectionTitle)) {
                Toggle(l10n.tr(.settingsAllInOneShowBottomBar), isOn: $settings.showAllInOneBottomBar)
                Text(l10n.tr(.settingsAllInOneHideBottomBarHint))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Toggle(l10n.tr(.settingsFreezeScreen), isOn: $settings.freezeScreenDuringCapture)
                Toggle(l10n.tr(.settingsRetinaScale2x), isOn: $settings.keepRetina2x)
                Toggle(l10n.tr(.settingsAdd1pxBorder), isOn: $settings.add1pxScreenshotBorder)
                Toggle(l10n.tr(.hudIncludeCursor), isOn: $settings.includeCursorInScreenshots)

                LabeledContent(l10n.tr(.exportFormatLabel)) {
                    NativeDeferredPopUpButton(
                        options: ExportImageFormat.allCases.map { .item($0, title: $0.displayName) },
                        selection: settings.defaultImageFormat
                    ) { chosen in
                        settings.defaultImageFormat = chosen
                    }
                }
                HStack {
                    Text(l10n.tr(.exportJPEGQuality))
                    Slider(value: $settings.jpegQuality, in: 0.15...1.0)
                    Text("\(Int(settings.jpegQuality * 100))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                }
                LabeledContent(l10n.tr(.menuSelfTimer)) {
                    NativeDeferredPopUpButton(
                        options: [3, 5, 10].map { .item($0, title: l10n.tr(.timerSecondsFormat, $0)) },
                        selection: settings.selfTimerSeconds
                    ) { chosen in
                        settings.selfTimerSeconds = chosen
                    }
                }
            }

            Section(l10n.tr(.settingsUpdateSectionTitle)) {
                Toggle(l10n.tr(.settingsAutoCheckUpdates), isOn: $settings.autoCheckUpdatesEnabled)

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(l10n.tr(.settingsAutoCheckUpdatesHint))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if settings.lastUpdateCheckTimestamp > 0 {
                            let lastDate = Date(timeIntervalSince1970: settings.lastUpdateCheckTimestamp)
                            Text(l10n.tr(.settingsLastCheckedFormat, l10n.relativeDateString(for: lastDate)))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Spacer()

                    Button {
                        updater.checkForUpdates(trigger: .manual)
                    } label: {
                        if updater.isChecking {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text(l10n.tr(.settingsCheckingForUpdates))
                            }
                        } else {
                            Label(l10n.tr(.settingsCheckForUpdatesButton), systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(updater.isChecking)
                }
            }

            Section {
                HStack {
                    Image(systemName: "checkmark.shield.fill").foregroundStyle(.green)
                    Text(l10n.tr(.aboutOfflinePrivacyBadge)).font(.caption.bold())
                    Spacer()
                    let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
                    Text(l10n.tr(.aboutVersionFormat, appVersion)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Pane 2: Wallpaper & Hide Desktop Clutter

private struct WallpaperSettingsPane: View {
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        let _ = l10n.revision
        Form {
            Section {
                LabeledContent(l10n.tr(.settingsHideDesktopMode)) {
                    NativeDeferredPopUpButton(
                        options: [
                            .item(DesktopHideMode.off, title: l10n.tr(.settingsHideDesktopOff)),
                            .item(DesktopHideMode.persistent, title: l10n.tr(.settingsHideDesktopPersistent)),
                            .item(DesktopHideMode.duringCaptureOnly, title: l10n.tr(.settingsHideDesktopDuringCapture))
                        ],
                        selection: settings.desktopHideMode
                    ) { newMode in
                        settings.desktopHideMode = newMode
                        DesktopClutterHider.shared.setHidden(newMode == .persistent)
                    }
                }

                LabeledContent(l10n.tr(.settingsHideDesktopFill)) {
                    NativeDeferredPopUpButton(
                        options: [
                            .item(DesktopMaskFillSource.systemWallpaper, title: l10n.tr(.settingsHideDesktopFillSystem)),
                            .item(DesktopMaskFillSource.solidColor, title: l10n.tr(.settingsHideDesktopFillSolid)),
                            .item(DesktopMaskFillSource.customWallpaper, title: l10n.tr(.settingsHideDesktopFillCustom))
                        ],
                        selection: settings.desktopMaskFillSource
                    ) { chosen in
                        settings.desktopMaskFillSource = chosen
                        DesktopClutterHider.shared.refreshBackdropAppearance()
                    }
                }

                if settings.desktopMaskFillSource == .solidColor {
                    ColorPicker(
                        l10n.tr(.bgTypeSolid),
                        selection: Binding(
                            get: { Color(nsColor: settings.desktopMaskSolidColor.nsColor) },
                            set: {
                                settings.desktopMaskSolidColor = RGBAColor(nsColor: NSColor($0))
                                DesktopClutterHider.shared.refreshBackdropAppearance()
                            }
                        )
                    )
                } else if settings.desktopMaskFillSource == .customWallpaper {
                    HStack {
                        Text(settings.desktopMaskCustomImagePath ?? "—")
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        Button(l10n.tr(.bgChooseImage)) {
                            let panel = NSOpenPanel()
                            panel.allowedContentTypes = [.png, .jpeg, .heic]
                            if panel.runModal() == .OK, let url = panel.url {
                                settings.desktopMaskCustomImagePath = url.path
                                DesktopClutterHider.shared.refreshBackdropAppearance()
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Pane 3: Global Shortcuts & Conflict Badges

private struct ShortcutsSettingsPane: View {
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var hotkeys = GlobalHotkeyManager.shared

    var body: some View {
        let _ = l10n.revision
        VStack(spacing: 10) {
            HStack {
                Button(l10n.tr(.actionOpenSystemSettings)) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Spacer()
                Button(l10n.tr(.actionReset)) {
                    hotkeys.resetToDefaults()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)

            List {
                ForEach(ShortcutAction.allCases) { action in
                    ShortcutRowView(action: action)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
        }
        .onAppear {
            hotkeys.refreshRegistrationsAndConflicts()
        }
    }
}

// MARK: - Pane 4: Quick Access Overlay (4 Corners, Thumbnail Size, Close After Drag)

private struct QuickAccessSettingsPane: View {
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        let _ = l10n.revision
        Form {
            Section {
                LabeledContent(l10n.tr(.settingsQuickAccessCorner)) {
                    NativeDeferredPopUpButton(
                        options: [
                            .item(OverlayCorner.bottomLeft, title: l10n.tr(.cornerBottomLeft), symbolName: "inset.filled.bottomleft.rectangle"),
                            .item(OverlayCorner.bottomRight, title: l10n.tr(.cornerBottomRight), symbolName: "inset.filled.bottomright.rectangle"),
                            .item(OverlayCorner.topLeft, title: l10n.tr(.cornerTopLeft), symbolName: "inset.filled.topleft.rectangle"),
                            .item(OverlayCorner.topRight, title: l10n.tr(.cornerTopRight), symbolName: "inset.filled.topright.rectangle")
                        ],
                        selection: settings.quickAccessCorner
                    ) { chosen in
                        settings.quickAccessCorner = chosen
                    }
                }

                HStack {
                    Text(l10n.tr(.settingsQuickAccessSize))
                    Slider(value: $settings.quickAccessCardWidth, in: 180...360, step: 4)
                    Text("\(Int(settings.quickAccessCardWidth)) pt")
                        .monospacedDigit()
                        .frame(width: 56, alignment: .trailing)
                }

                Toggle(l10n.tr(.settingsCloseAfterDragging), isOn: $settings.closeOverlayAfterDragging)

                HStack {
                    Text(l10n.tr(.settingsQuickAccessAutoDismiss))
                    Slider(value: $settings.quickAccessAutoDismissSeconds, in: 0...60, step: 1)
                    Text(l10n.tr(.timerSecondsFormat, Int(settings.quickAccessAutoDismissSeconds)))
                        .monospacedDigit()
                        .frame(width: 56, alignment: .trailing)
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Pane 5: Annotate Defaults & Brand Presets

private struct AnnotateSettingsPane: View {
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        let _ = l10n.revision
        Form {
            Section {
                Toggle(l10n.tr(.settingsDrawObjectShadow), isOn: $settings.drawShadowOnAnnotations)
            }

            Section(l10n.tr(.bgBrandPresets)) {
                ForEach(settings.brandPresets) { preset in
                    HStack {
                        Text(preset.localizedDisplayName)
                        Spacer()
                        if preset.builtInNameKeyRaw == nil {
                            Button(role: .destructive) {
                                settings.brandPresets.removeAll { $0.id == preset.id }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Pane 6: Screen Recording & Studio Defaults

private struct RecordingSettingsPane: View {
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        let _ = l10n.revision
        Form {
            LabeledContent(l10n.tr(.recFrameRate)) {
                NativeDeferredPopUpButton(
                    options: [
                        .item(30, title: "30 fps"),
                        .item(60, title: "60 fps")
                    ],
                    selection: settings.recordingFrameRate
                ) { chosen in
                    settings.recordingFrameRate = chosen
                }
            }
            Toggle(l10n.tr(.recSystemAudio), isOn: $settings.recordSystemAudioByDefault)
            Toggle(l10n.tr(.recMicrophone), isOn: $settings.recordMicByDefault)
            Toggle(l10n.tr(.recShowClicks), isOn: $settings.recordClicksByDefault)
            Toggle(l10n.tr(.recShowKeystrokes), isOn: $settings.recordKeystrokesByDefault)
        }
        .formStyle(.grouped)
    }
}

// MARK: - Pane 7: Storage & Tiered Disk Quota Governance (ADR-13)

private struct StorageSettingsPane: View {
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        let _ = l10n.revision
        Form {
            Section {
                Toggle(l10n.tr(.settingsAutoSaveFiles), isOn: $settings.autoSaveToFolder)
                HStack {
                    VStack(alignment: .leading) {
                        Text(l10n.tr(.settingsSaveFolder))
                        Text(settings.exportFolderPath).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(l10n.tr(.settingsChooseFolder)) {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        if panel.runModal() == .OK, let url = panel.url {
                            settings.exportFolderPath = url.path
                        }
                    }
                }
                TextField(l10n.tr(.settingsFilenameTemplate), text: $settings.filenameTemplate)
            }

            Section {
                Stepper("\(l10n.tr(.settingsHistoryRetentionDays)): \(settings.screenshotRetentionDays)", value: $settings.screenshotRetentionDays, in: 1...365)
                Stepper("\(l10n.tr(.settingsVideoRawSlimDays)): \(settings.videoRawSlimDays)", value: $settings.videoRawSlimDays, in: 1...90)
                HStack {
                    Text(l10n.tr(.settingsVideoQuotaGB))
                    Slider(value: $settings.videoQuotaGB, in: 2...100, step: 1)
                    Text("\(Int(settings.videoQuotaGB)) GB").monospacedDigit()
                }
                Button(l10n.tr(.settingsRunCleanupNow)) {
                    _ = HistoryManager.shared.performLifecycleCleanup()
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Pane 8: System Permissions Guide

private struct PermissionsSettingsPane: View {
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var perms = PermissionCoordinator.shared
    @State private var permissionPollTimer: Timer?

    var body: some View {
        let _ = l10n.revision
        Form {
            permissionRow(
                title: l10n.tr(.permScreenRecordingTitle),
                desc: l10n.tr(.permScreenRecordingDesc),
                granted: perms.hasScreenRecording
            ) {
                _ = perms.requestScreenRecording()
            }

            permissionRow(
                title: l10n.tr(.permAccessibilityTitle),
                desc: l10n.tr(.permAccessibilityDesc),
                granted: perms.hasAccessibility
            ) {
                _ = perms.requestAccessibility()
            }

            permissionRow(
                title: l10n.tr(.permInputMonitoringTitle),
                desc: l10n.tr(.permInputMonitoringDesc),
                granted: perms.hasInputMonitoring
            ) {
                if perms.requestInputMonitoring() {
                    GlobalHotkeyManager.shared.reinstallConflictKeypressObserverIfNeeded()
                }
            }

            permissionRow(
                title: l10n.tr(.permMicrophoneTitle),
                desc: l10n.tr(.permMicrophoneDesc),
                granted: perms.hasMicrophone
            ) {
                Task { _ = await perms.requestMicrophone() }
            }

            permissionRow(
                title: l10n.tr(.permCameraTitle),
                desc: l10n.tr(.permCameraDesc),
                granted: perms.hasCamera
            ) {
                Task { _ = await perms.requestCamera() }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            perms.refreshStatuses()
            if !perms.hasScreenRecording {
                ScreenRecordingGrantMonitor.shared.start()
            }
            permissionPollTimer?.invalidate()
            permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
                Task { @MainActor in
                    let hadInput = PermissionCoordinator.shared.hasInputMonitoring
                    PermissionCoordinator.shared.refreshStatuses()
                    if !hadInput && PermissionCoordinator.shared.hasInputMonitoring {
                        GlobalHotkeyManager.shared.reinstallConflictKeypressObserverIfNeeded()
                    }
                }
            }
        }
        .onDisappear {
            permissionPollTimer?.invalidate()
            permissionPollTimer = nil
        }
    }

    private func permissionRow(title: String, desc: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                if !desc.isEmpty {
                    Text(desc).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if granted {
                Label(l10n.tr(.permGranted), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Button(l10n.tr(.permRequestAccess), action: action)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Interactive Shortcut Recorder Row with Red Conflict Badge

private struct ShortcutRowView: View {
    let action: ShortcutAction
    @ObservedObject private var hotkeys = GlobalHotkeyManager.shared
    @ObservedObject private var l10n = LocalizationManager.shared
    @State private var isRecordingKey = false
    @State private var keyMonitor: Any?

    var body: some View {
        let _ = l10n.revision
        let currentCombo = hotkeys.combo(for: action)
        let conflict = hotkeys.activeConflicts[action]

        HStack(spacing: 10) {
            Text(l10n.tr(action.titleKey))
                .font(.system(size: 13, weight: .medium))

            if let conflict {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(l10n.tr(.conflictBadgeLabel))
                }
                .font(.system(size: 10.5, weight: .bold))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.red.opacity(0.16), in: Capsule())
                .foregroundStyle(.red)
                .help(l10n.tr(conflict == .macOSSystemScreenshot ? .conflictSourceSystemScreenshot : .conflictSourceThirdPartyApp))
            }

            Spacer()

            Button {
                toggleKeyRecording()
            } label: {
                Text(isRecordingKey ? l10n.tr(.shortcutRecordingPrompt) : (currentCombo?.displayString ?? l10n.tr(.shortcutUnbound)))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .frame(minWidth: 110)
            }
            .buttonStyle(.bordered)
            .tint(isRecordingKey ? .accentColor : nil)

            if currentCombo != nil {
                Button {
                    hotkeys.setCombo(nil, for: action)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(l10n.tr(.actionClear))
            }
        }
        .padding(.vertical, 3)
    }

    private func toggleKeyRecording() {
        if isRecordingKey {
            stopRecording()
            return
        }
        isRecordingKey = true
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if Int(event.keyCode) == kVK_Escape {
                stopRecording()
                return nil
            }
            let mods = KeyCombo.Modifiers(cocoaFlags: event.modifierFlags)
            guard mods.command || mods.control || mods.option else {
                return nil
            }
            let combo = KeyCombo(keyCode: UInt32(event.keyCode), modifiers: mods)
            hotkeys.setCombo(combo, for: action)
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        isRecordingKey = false
        if let mon = keyMonitor {
            NSEvent.removeMonitor(mon)
            keyMonitor = nil
        }
    }
}

// MARK: - Pane 7: Capture & Translate Engine + Keychain Credentials

private struct TranslateSettingsPane: View {
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var settings = AppSettings.shared

    @State private var deeplKey: String = ""
    @State private var googleKey: String = ""
    @State private var baiduAppID: String = ""
    @State private var baiduSecret: String = ""
    @State private var tencentSecretID: String = ""
    @State private var tencentSecretKey: String = ""
    @State private var openAIKey: String = ""

    @State private var isTesting: Bool = false
    @State private var testStatusMessage: String?
    @State private var testSucceeded: Bool = false

    private var activeEngine: TranslationEngineKind {
        TranslationEngineKind(rawValue: settings.translationEngine) ?? .appleOffline
    }

    var body: some View {
        let _ = l10n.revision
        Form {
            Section {
                LabeledContent(l10n.tr(.translateEngineLabel)) {
                    NativeDeferredPopUpButton(
                        options: TranslationEngineKind.allCases.map { .item($0, title: l10n.tr($0.titleKey)) },
                        selection: activeEngine
                    ) { newEngine in
                        settings.translationEngine = newEngine.rawValue
                        testStatusMessage = nil
                    }
                }

                LabeledContent(l10n.tr(.translateTargetLangLabel)) {
                    NativeDeferredPopUpButton(
                        options: [.item("", title: l10n.tr(.translateTargetAuto)), .separator]
                            + SupportedLanguage.allCases.map { .item($0.rawValue, title: "\($0.nativeDisplayName) (\($0.rawValue))") },
                        selection: settings.translationTargetLanguage
                    ) { chosen in
                        settings.translationTargetLanguage = chosen
                    }
                }

                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.green)
                        .font(.system(size: 13))
                    Text(l10n.tr(.translatePrivacyNote))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if activeEngine.isOnline {
                Section(l10n.tr(activeEngine.titleKey)) {
                    providerCredentialFields(for: activeEngine)

                    HStack(spacing: 10) {
                        Button {
                            runConnectionTest()
                        } label: {
                            if isTesting {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text(l10n.tr(.translateTestConnection))
                                }
                            } else {
                                Text(l10n.tr(.translateTestConnection))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isTesting)

                        if let status = testStatusMessage {
                            HStack(spacing: 5) {
                                Image(systemName: testSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(testSucceeded ? .green : .red)
                                Text(status)
                                    .font(.caption)
                                    .foregroundStyle(testSucceeded ? .green : .red)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            loadCredentials()
        }
        .onDisappear {
            saveAllCredentials()
        }
    }

    @ViewBuilder
    private func providerCredentialFields(for engine: TranslationEngineKind) -> some View {
        switch engine {
        case .appleOffline:
            EmptyView()
        case .deepL:
            SecureField(l10n.tr(.translateAPIKeyLabel), text: credentialBinding($deeplKey, slot: .deeplAPIKey))
        case .google:
            SecureField(l10n.tr(.translateAPIKeyLabel), text: credentialBinding($googleKey, slot: .googleAPIKey))
        case .baidu:
            TextField(l10n.tr(.translateAppIDLabel), text: credentialBinding($baiduAppID, slot: .baiduAppID))
            SecureField(l10n.tr(.translateSecretKeyLabel), text: credentialBinding($baiduSecret, slot: .baiduSecret))
        case .tencent:
            TextField(l10n.tr(.translateSecretIDLabel), text: credentialBinding($tencentSecretID, slot: .tencentSecretID))
            SecureField(l10n.tr(.translateSecretKeyLabel), text: credentialBinding($tencentSecretKey, slot: .tencentSecretKey))
        case .openAICompatible:
            TextField(l10n.tr(.translateBaseURLLabel), text: $settings.translationOpenAIBaseURL)
            TextField(l10n.tr(.translateModelLabel), text: $settings.translationOpenAIModel)
            SecureField(l10n.tr(.translateAPIKeyLabel), text: credentialBinding($openAIKey, slot: .openAIAPIKey))
        }
    }

    private func credentialBinding(_ state: Binding<String>, slot: TranslationCredentialKey) -> Binding<String> {
        Binding(
            get: { state.wrappedValue },
            set: { newVal in
                state.wrappedValue = newVal
                TranslationCredentialStore.save(newVal, for: slot)
            }
        )
    }

    private func loadCredentials() {
        deeplKey = TranslationCredentialStore.load(.deeplAPIKey) ?? ""
        googleKey = TranslationCredentialStore.load(.googleAPIKey) ?? ""
        baiduAppID = TranslationCredentialStore.load(.baiduAppID) ?? ""
        baiduSecret = TranslationCredentialStore.load(.baiduSecret) ?? ""
        tencentSecretID = TranslationCredentialStore.load(.tencentSecretID) ?? ""
        tencentSecretKey = TranslationCredentialStore.load(.tencentSecretKey) ?? ""
        openAIKey = TranslationCredentialStore.load(.openAIAPIKey) ?? ""
    }

    private func saveAllCredentials() {
        TranslationCredentialStore.save(deeplKey, for: .deeplAPIKey)
        TranslationCredentialStore.save(googleKey, for: .googleAPIKey)
        TranslationCredentialStore.save(baiduAppID, for: .baiduAppID)
        TranslationCredentialStore.save(baiduSecret, for: .baiduSecret)
        TranslationCredentialStore.save(tencentSecretID, for: .tencentSecretID)
        TranslationCredentialStore.save(tencentSecretKey, for: .tencentSecretKey)
        TranslationCredentialStore.save(openAIKey, for: .openAIAPIKey)
    }

    private func runConnectionTest() {
        saveAllCredentials()
        let engine = activeEngine
        guard engine.isOnline else { return }

        isTesting = true
        testStatusMessage = nil

        let baseURL = settings.translationOpenAIBaseURL
        let model = settings.translationOpenAIModel

        Task {
            do {
                let provider = try OnlineTranslationProviderFactory.make(
                    engine,
                    openAIBaseURL: baseURL,
                    openAIModel: model
                )
                let results = try await provider.translate(texts: ["Hello"], to: .zhHans)
                await MainActor.run {
                    isTesting = false
                    if let first = results.first, !first.isEmpty {
                        testSucceeded = true
                        testStatusMessage = l10n.tr(.translateTestSuccess)
                    } else {
                        testSucceeded = false
                        testStatusMessage = l10n.tr(.translateTestFailedFormat, "Empty translation result")
                    }
                }
            } catch {
                await MainActor.run {
                    isTesting = false
                    testSucceeded = false
                    testStatusMessage = l10n.tr(.translateTestFailedFormat, error.localizedDescription)
                }
            }
        }
    }
}
