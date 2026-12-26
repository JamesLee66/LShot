import Foundation
import Combine
import AppKit
import LShotCore
import LShotAutomation
import LShotCapture
import LShotOverlay
import LShotRecording

/// Pure Menu Bar (`LSUIElement`) controller with instant 12-language `NSMenu` hot-reload,
/// live shortcut conflict indicators, and active-recording red live timer stop button (`⏺ MM:SS`).
@MainActor
public final class MenuBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var cancellables = Set<AnyCancellable>()
    private var menuNeedsRebuild = false
    private var rebuildScheduled = false

    public override init() {
        super.init()
        setupStatusItem()
        rebuildMenu()

        NotificationCenter.default.publisher(for: .lshotLanguageDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshStatusItemAppearance()
                self?.scheduleDeferredMenuRebuild()
            }
            .store(in: &cancellables)

        GlobalHotkeyManager.shared.$bindings
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleDeferredMenuRebuild() }
            .store(in: &cancellables)

        GlobalHotkeyManager.shared.$activeConflicts
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleDeferredMenuRebuild() }
            .store(in: &cancellables)

        DesktopClutterHider.shared.$isCurrentlyHidden
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleDeferredMenuRebuild() }
            .store(in: &cancellables)

        Publishers.CombineLatest3(
            MultiTrackScreenRecorder.shared.$isRecording,
            MultiTrackScreenRecorder.shared.$isPaused,
            MultiTrackScreenRecorder.shared.$elapsedSeconds
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _ in
            self?.refreshStatusItemAppearance()
        }
        .store(in: &cancellables)
    }

    public func menuWillOpen(_ menu: NSMenu) {
        GlobalHotkeyManager.shared.refreshRegistrationsAndConflicts()
        rebuildMenu()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        refreshStatusItemAppearance()
    }

    private func refreshStatusItemAppearance() {
        guard let btn = statusItem?.button else { return }
        let recorder = MultiTrackScreenRecorder.shared
        let l10n = LocalizationManager.shared

        if recorder.isRecording {
            statusItem.menu = nil
            btn.target = self
            btn.action = #selector(handleRecordingStatusButtonClick(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])

            let mins = Int(recorder.elapsedSeconds) / 60
            let secs = Int(recorder.elapsedSeconds) % 60
            let symbolName = recorder.isPaused ? "pause.circle.fill" : "record.circle.fill"
            let tintColor: NSColor = recorder.isPaused ? .systemOrange : .systemRed
            let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .bold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [tintColor]))
            let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: l10n.tr(.recStopButton))?
                .withSymbolConfiguration(cfg)
            img?.isTemplate = false

            btn.image = img
            btn.imagePosition = .imageLeading
            btn.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
            btn.title = String(format: " %02d:%02d", mins, secs)
            btn.toolTip = l10n.tr(.menuBarStopRecordingTooltip)
        } else {
            btn.target = nil
            btn.action = nil
            btn.title = ""
            btn.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "LShot")
            btn.image?.isTemplate = true
            btn.imagePosition = .imageOnly
            statusItem.menu = menu
            btn.toolTip = "\(l10n.tr(.appName)) — \(l10n.tr(.aboutOfflinePrivacyBadge))"
        }
    }

    @objc private func handleRecordingStatusButtonClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = (event?.type == .rightMouseUp) || (event?.modifierFlags.contains(.control) == true)
        if isRightClick {
            let l10n = LocalizationManager.shared
            let recMenu = NSMenu()
            let pauseTitle = MultiTrackScreenRecorder.shared.isPaused ? l10n.tr(.recResumeButton) : l10n.tr(.recPauseButton)
            let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(handleToggleRecordingPause), keyEquivalent: "")
            pauseItem.target = self
            recMenu.addItem(pauseItem)

            let stopItem = NSMenuItem(title: l10n.tr(.recStopButton), action: #selector(handleStopActiveRecording), keyEquivalent: "")
            stopItem.target = self
            recMenu.addItem(stopItem)

            recMenu.addItem(.separator())
            let cancelItem = NSMenuItem(title: l10n.tr(.actionCancel), action: #selector(handleCancelActiveRecording), keyEquivalent: "")
            cancelItem.target = self
            recMenu.addItem(cancelItem)

            recMenu.popUp(positioning: nil, at: CGPoint(x: 0, y: sender.bounds.height + 4), in: sender)
        } else {
            RecordingHUDCoordinator.shared.stopRecordingFromBar()
        }
    }

    @objc private func handleToggleRecordingPause() {
        MultiTrackScreenRecorder.shared.togglePause()
    }

    @objc private func handleStopActiveRecording() {
        RecordingHUDCoordinator.shared.stopRecordingFromBar()
    }

    @objc private func handleCancelActiveRecording() {
        RecordingHUDCoordinator.shared.cancelRecordingFromBar()
    }

    private func scheduleDeferredMenuRebuild() {
        menuNeedsRebuild = true
        guard !rebuildScheduled else { return }
        rebuildScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.rebuildScheduled = false
            if self.menuNeedsRebuild {
                self.rebuildMenu()
            }
        }
    }

    public func rebuildMenu() {
        menuNeedsRebuild = false
        menu.removeAllItems()
        let l10n = LocalizationManager.shared

        addShortcutItem(.allInOne, icon: "sparkles.rectangle.stack")
        menu.addItem(.separator())

        addShortcutItem(.captureArea, icon: "viewfinder")
        addShortcutItem(.capturePreviousArea, icon: "arrow.clockwise.circle")
        addShortcutItem(.captureWindow, icon: "macwindow")
        addShortcutItem(.captureFullscreen, icon: "rectangle.inset.filled")
        addShortcutItem(.selfTimer, icon: "timer")
        addShortcutItem(.scrollingCapture, icon: "arrow.up.and.down.square")
        menu.addItem(.separator())

        addShortcutItem(.recordScreen, icon: "record.circle")
        addShortcutItem(.recordGIF, icon: "photo.stack")
        menu.addItem(.separator())

        addShortcutItem(.captureTextOCR, icon: "text.viewfinder")
        addShortcutItem(.captureTranslate, icon: "character.bubble")
        addShortcutItem(.pinFromClipboard, icon: "pin")
        addShortcutItem(.annotateFromClipboard, icon: "pencil.and.outline")

        let openItem = NSMenuItem(title: l10n.tr(.menuOpenFromFile), action: #selector(handleOpenFile), keyEquivalent: "o")
        openItem.keyEquivalentModifierMask = [.command]
        openItem.target = self
        openItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        menu.addItem(openItem)

        menu.addItem(.separator())

        addShortcutItem(.openHistory, icon: "clock.arrow.circlepath")
        addShortcutItem(.restoreRecentlyClosed, icon: "arrow.uturn.backward.square")

        let desktopTitle = DesktopClutterHider.shared.isCurrentlyHidden
            ? l10n.tr(.menuShowDesktopIcons)
            : l10n.tr(.menuHideDesktopIcons)
        let deskItem = NSMenuItem(title: desktopTitle, action: #selector(handleToggleDesktop), keyEquivalent: "")
        deskItem.target = self
        deskItem.state = DesktopClutterHider.shared.isCurrentlyHidden ? .on : .off
        deskItem.image = NSImage(systemSymbolName: "menubar.dock.rectangle", accessibilityDescription: nil)
        applyKeyEquivalentIfClean(to: deskItem, for: .toggleDesktopIcons)
        menu.addItem(deskItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: l10n.tr(.menuSettings), action: #selector(handleOpenSettings), keyEquivalent: ",")
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(settingsItem)

        let permItem = NSMenuItem(title: l10n.tr(.menuPermissions), action: #selector(handleOpenPermissions), keyEquivalent: "")
        permItem.target = self
        permItem.image = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: nil)
        menu.addItem(permItem)

        let updateItem = NSMenuItem(title: l10n.tr(.menuCheckForUpdates), action: #selector(handleCheckForUpdates), keyEquivalent: "")
        updateItem.target = self
        updateItem.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)
        menu.addItem(updateItem)

        let aboutItem = NSMenuItem(title: l10n.tr(.menuAbout), action: #selector(handleAbout), keyEquivalent: "")
        aboutItem.target = self
        aboutItem.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        menu.addItem(aboutItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: l10n.tr(.menuQuit), action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.keyEquivalentModifierMask = [.command]
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func addShortcutItem(_ action: ShortcutAction, icon: String) {
        let l10n = LocalizationManager.shared
        let hotkeys = GlobalHotkeyManager.shared
        let baseTitle = l10n.tr(action.titleKey)
        let conflict = hotkeys.activeConflicts[action]

        let displayTitle = (conflict != nil)
            ? "\(baseTitle)  ⚠️ \(l10n.tr(.conflictBadgeLabel))"
            : baseTitle

        let item = NSMenuItem(title: displayTitle, action: #selector(handleMenuAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = action.rawValue
        item.image = NSImage(systemSymbolName: icon, accessibilityDescription: baseTitle)
        if let conflict {
            item.toolTip = l10n.tr(conflict == .macOSSystemScreenshot ? .conflictSourceSystemScreenshot : .conflictSourceThirdPartyApp)
        } else {
            item.toolTip = baseTitle
        }
        applyKeyEquivalentIfClean(to: item, for: action)
        menu.addItem(item)
    }

    private func applyKeyEquivalentIfClean(to item: NSMenuItem, for action: ShortcutAction) {
        guard let combo = GlobalHotkeyManager.shared.combo(for: action) else { return }
        item.keyEquivalent = combo.menuKeyEquivalent
        item.keyEquivalentModifierMask = combo.modifiers.cocoaModifierFlags
    }

    @objc private func handleMenuAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let action = ShortcutAction(rawValue: raw) else { return }
        AppCoordinator.shared.performShortcutAction(action)
    }

    @objc private func handleOpenFile() {
        AppCoordinator.shared.openFileDialog()
    }

    @objc private func handleToggleDesktop() {
        DesktopClutterHider.shared.togglePersistentHide()
    }

    @objc private func handleOpenSettings() {
        SettingsWindowManager.shared.showSettings(tab: .general)
    }

    @objc private func handleOpenPermissions() {
        SettingsWindowManager.shared.showSettings(tab: .permissions)
    }

    @objc private func handleCheckForUpdates() {
        AppUpdateManager.shared.checkForUpdates(trigger: .manual)
    }

    @objc private func handleAbout() {
        let l10n = LocalizationManager.shared
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
        alert.messageText = l10n.tr(.appName)
        alert.informativeText = "\(l10n.tr(.aboutVersionFormat, appVersion))\n\(l10n.tr(.aboutOfflinePrivacyBadge))"
        alert.addButton(withTitle: l10n.tr(.actionClose))
        alert.runModal()
    }

    @objc private func handleQuit() {
        DesktopClutterHider.shared.setHidden(false)
        NSApp.terminate(nil)
    }
}

// MARK: - Application Delegate & Entry Point

@MainActor
public final class LShotAppDelegate: NSObject, NSApplicationDelegate {
    private var menuBarController: MenuBarController?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        _ = LocalizationManager.shared
        _ = AppSettings.shared
        _ = AppCoordinator.shared
        self.menuBarController = MenuBarController()

        ScreenRecordingGrantMonitor.shared.onVerifiedGrant = {
            Task.detached(priority: .utility) {
                await ScreenSnapshotService.shared.prewarmCapturePipeline()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                Task { @MainActor in
                    OnboardingWizardController.shared.finish()
                    SettingsWindowManager.shared.showSettings(tab: .general)
                }
            }
        }
        ScreenRecordingGrantMonitor.shared.onRequiresRelaunch = {
            Task { @MainActor in
                AppRelauncher.relaunchOpeningSettingsGeneral()
            }
        }

        OnboardingWizardController.shared.presentAtLaunchIfNeeded()

        if UserDefaults.standard.bool(forKey: AppRelauncher.openSettingsGeneralKey) {
            UserDefaults.standard.removeObject(forKey: AppRelauncher.openSettingsGeneralKey)
            SettingsWindowManager.shared.showSettings(tab: .general)
        }

        if !PermissionCoordinator.shared.hasScreenRecording,
           UserDefaults.standard.bool(forKey: OnboardingFlowPolicy.hasShownKey) {
            ScreenRecordingGrantMonitor.shared.start()
        } else if PermissionCoordinator.shared.hasScreenRecording {
            Task.detached(priority: .utility) {
                await ScreenSnapshotService.shared.prewarmCapturePipeline()
            }
        }

        // Run tiered 30d/7d/quota lifecycle maintenance silently after launch
        Task { @MainActor in
            _ = HistoryManager.shared.performLifecycleCleanup()
        }

        // Start automatic GitHub Release update monitoring (respects autoCheckUpdatesEnabled & onboarding state)
        AppUpdateManager.shared.startLifecycleMonitoring()
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let scheme = url.scheme?.lowercased(), URLSchemeRouter.supportedSchemes.contains(scheme) {
                AppCoordinator.shared.handleURL(url)
            } else if url.isFileURL {
                AppCoordinator.shared.openExternalFile(url)
            }
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        DesktopClutterHider.shared.setHidden(false)
    }
}

@main
enum LShotApplicationMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = MainActor.assumeIsolated { LShotAppDelegate() }
        app.delegate = delegate
        app.run()
    }
}
