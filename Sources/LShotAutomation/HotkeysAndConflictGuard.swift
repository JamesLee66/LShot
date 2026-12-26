import Foundation
import Combine
import Carbon
import AppKit
import LShotCore

/// All global actions bindable in LShot.
public enum ShortcutAction: String, CaseIterable, Codable, Identifiable, Sendable {
    case allInOne
    case captureArea
    case captureFullscreen
    case captureWindow
    case capturePreviousArea
    case scrollingCapture
    case selfTimer
    case captureTextOCR
    case captureTranslate
    case recordScreen
    case recordGIF
    case pinFromClipboard
    case annotateFromClipboard
    case openHistory
    case toggleDesktopIcons
    case restoreRecentlyClosed

    public var id: String { rawValue }

    public var titleKey: L10nKey {
        switch self {
        case .allInOne: return .menuAllInOne
        case .captureArea: return .menuCaptureArea
        case .captureFullscreen: return .menuCaptureFullscreen
        case .captureWindow: return .menuCaptureWindow
        case .capturePreviousArea: return .menuCapturePreviousArea
        case .scrollingCapture: return .menuScrollingCapture
        case .selfTimer: return .menuSelfTimer
        case .captureTextOCR: return .menuCaptureTextOCR
        case .captureTranslate: return .menuCaptureTranslate
        case .recordScreen: return .menuRecordScreen
        case .recordGIF: return .menuRecordGIF
        case .pinFromClipboard: return .menuPinFromClipboard
        case .annotateFromClipboard: return .menuAnnotateFromClipboard
        case .openHistory: return .menuCaptureHistory
        case .toggleDesktopIcons: return .menuHideDesktopIcons
        case .restoreRecentlyClosed: return .menuRestoreRecentlyClosed
        }
    }

    /// Out-of-the-box native `⌘⇧` default shortcuts (ADR-12).
    public var defaultKeyCombo: KeyCombo? {
        let cmdShift = KeyCombo.Modifiers(command: true, shift: true)
        switch self {
        case .captureTranslate:    return KeyCombo(keyCode: UInt32(kVK_ANSI_1), modifiers: cmdShift) // ⌘⇧1
        case .captureTextOCR:      return KeyCombo(keyCode: UInt32(kVK_ANSI_2), modifiers: cmdShift) // ⌘⇧2
        case .captureFullscreen:   return KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: cmdShift) // ⌘⇧3
        case .captureArea:         return KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: cmdShift) // ⌘⇧4
        case .allInOne:            return KeyCombo(keyCode: UInt32(kVK_ANSI_5), modifiers: cmdShift) // ⌘⇧5
        case .capturePreviousArea: return KeyCombo(keyCode: UInt32(kVK_ANSI_6), modifiers: cmdShift) // ⌘⇧6
        case .scrollingCapture:    return KeyCombo(keyCode: UInt32(kVK_ANSI_7), modifiers: cmdShift) // ⌘⇧7
        case .selfTimer:           return KeyCombo(keyCode: UInt32(kVK_ANSI_8), modifiers: cmdShift) // ⌘⇧8
        case .recordScreen:        return KeyCombo(keyCode: UInt32(kVK_ANSI_9), modifiers: cmdShift) // ⌘⇧9
        case .recordGIF:           return KeyCombo(keyCode: UInt32(kVK_ANSI_0), modifiers: cmdShift) // ⌘⇧0
        case .captureWindow, .pinFromClipboard, .annotateFromClipboard,
             .openHistory, .toggleDesktopIcons, .restoreRecentlyClosed:
            return nil
        }
    }
}

public struct KeyCombo: Codable, Equatable, Hashable, Sendable {
    public struct Modifiers: Codable, Equatable, Hashable, Sendable {
        public var command: Bool
        public var shift: Bool
        public var option: Bool
        public var control: Bool

        public init(command: Bool = false, shift: Bool = false, option: Bool = false, control: Bool = false) {
            self.command = command
            self.shift = shift
            self.option = option
            self.control = control
        }

        public init(cocoaFlags: NSEvent.ModifierFlags) {
            self.command = cocoaFlags.contains(.command)
            self.shift = cocoaFlags.contains(.shift)
            self.option = cocoaFlags.contains(.option)
            self.control = cocoaFlags.contains(.control)
        }

        public init(cgEventFlags: CGEventFlags) {
            self.command = cgEventFlags.contains(.maskCommand)
            self.shift = cgEventFlags.contains(.maskShift)
            self.option = cgEventFlags.contains(.maskAlternate)
            self.control = cgEventFlags.contains(.maskControl)
        }

        public var carbonFlags: UInt32 {
            var mask: UInt32 = 0
            if command { mask |= UInt32(cmdKey) }
            if shift { mask |= UInt32(shiftKey) }
            if option { mask |= UInt32(optionKey) }
            if control { mask |= UInt32(controlKey) }
            return mask
        }

        public var cocoaModifierFlags: NSEvent.ModifierFlags {
            var flags: NSEvent.ModifierFlags = []
            if command { flags.insert(.command) }
            if shift { flags.insert(.shift) }
            if option { flags.insert(.option) }
            if control { flags.insert(.control) }
            return flags
        }

        /// Apple `com.apple.symbolichotkeys` modifier bitmask (Command=1<<20, Shift=1<<17, Option=1<<19, Control=1<<18).
        public var appleSymbolicMask: Int {
            var mask = 0
            if shift { mask |= (1 << 17) }
            if control { mask |= (1 << 18) }
            if option { mask |= (1 << 19) }
            if command { mask |= (1 << 20) }
            return mask
        }
    }

    public var keyCode: UInt32
    public var modifiers: Modifiers

    public init(keyCode: UInt32, modifiers: Modifiers) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public var displayString: String {
        var s = ""
        if modifiers.control { s += "⌃" }
        if modifiers.option { s += "⌥" }
        if modifiers.command { s += "⌘" }
        if modifiers.shift { s += "⇧" }
        s += Self.keyLabel(for: keyCode)
        return s
    }

    public var menuKeyEquivalent: String {
        Self.keyLabel(for: keyCode).lowercased()
    }

    public static func keyLabel(for code: UInt32) -> String {
        switch Int(code) {
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_Space: return "␣"
        default: return "Key\(code)"
        }
    }
}

public enum ShortcutConflictSource: String, Codable, Equatable, Sendable {
    case macOSSystemScreenshot
    case thirdPartyApplication
}

/// Inspects `~/Library/Preferences/com.apple.symbolichotkeys.plist` to detect active macOS system screenshot
/// shortcuts (IDs 28, 29, 30, 31, 184) overlapping with LShot's shortcuts.
public enum SymbolicHotkeysInspector {
    /// Screenshot & screen-recording symbolic hotkey IDs in macOS:
    /// 28 = Save picture of screen as a file (⌘⇧3)
    /// 29 = Copy picture of screen to clipboard (⌃⌘⇧3)
    /// 30 = Save picture of selected area as a file (⌘⇧4)
    /// 31 = Copy picture of selected area to clipboard (⌃⌘⇧4)
    /// 184 = Screenshot and recording options (⌘⇧5)
    public static let systemScreenshotIDs: [String] = ["28", "29", "30", "31", "184"]

    public static func loadSystemOccupiedCombos() -> Set<KeyCombo> {
        let plistURL = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Preferences/com.apple.symbolichotkeys.plist")
        guard let dict = NSDictionary(contentsOf: plistURL) as? [String: Any] else {
            // If plist has never been customized on fresh macOS, ⌘⇧3, ⌘⇧4, ⌘⇧5 are enabled by default!
            return defaultFreshMacOSScreenshotCombos()
        }
        return parseOccupiedCombos(from: dict)
    }

    public static func parseOccupiedCombos(from rootPlist: [String: Any]) -> Set<KeyCombo> {
        guard let hotkeys = rootPlist["AppleSymbolicHotKeys"] as? [String: Any] else {
            return defaultFreshMacOSScreenshotCombos()
        }
        let defaultsMap: [String: KeyCombo] = [
            "28": KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: .init(command: true, shift: true)),
            "30": KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: .init(command: true, shift: true)),
            "184": KeyCombo(keyCode: UInt32(kVK_ANSI_5), modifiers: .init(command: true, shift: true))
        ]

        var occupied = Set<KeyCombo>()
        for id in systemScreenshotIDs {
            guard let entry = hotkeys[id] as? [String: Any] else {
                if let fallback = defaultsMap[id] {
                    occupied.insert(fallback)
                }
                continue
            }
            let enabled = (entry["enabled"] as? Bool) ?? ((entry["enabled"] as? NSNumber)?.boolValue ?? true)
            guard enabled else { continue }

            if let value = entry["value"] as? [String: Any],
               let params = value["parameters"] as? [Any],
               params.count >= 3,
               let keyCodeInt = (params[1] as? NSNumber)?.intValue,
               let flagMask = (params[2] as? NSNumber)?.intValue {
                let mods = KeyCombo.Modifiers(
                    command: (flagMask & (1 << 20)) != 0,
                    shift: (flagMask & (1 << 17)) != 0,
                    option: (flagMask & (1 << 19)) != 0,
                    control: (flagMask & (1 << 18)) != 0
                )
                occupied.insert(KeyCombo(keyCode: UInt32(keyCodeInt), modifiers: mods))
            } else if let fallback = defaultsMap[id] {
                occupied.insert(fallback)
            }
        }
        return occupied
    }

    public static func defaultFreshMacOSScreenshotCombos() -> Set<KeyCombo> {
        let cs = KeyCombo.Modifiers(command: true, shift: true)
        return [
            KeyCombo(keyCode: UInt32(kVK_ANSI_3), modifiers: cs),
            KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: cs),
            KeyCombo(keyCode: UInt32(kVK_ANSI_5), modifiers: cs)
        ]
    }
}

/// Manages global shortcut registration, zero-nag conflict tracking, and ADR-12 on-press conflict blocking alerts.
@MainActor
public final class GlobalHotkeyManager: ObservableObject {
    public static let shared = GlobalHotkeyManager()

    @Published public private(set) var bindings: [ShortcutAction: KeyCombo] = [:]
    @Published public private(set) var activeConflicts: [ShortcutAction: ShortcutConflictSource] = [:]

    public var onActionTriggered: ((ShortcutAction) -> Void)?
    public var onOpenShortcutSettingsRequested: (() -> Void)?

    private let defaults: UserDefaults
    private let storageKey = "com.lshot.shortcuts.bindings.v1"

    private var registeredRefs: [UInt32: EventHotKeyRef] = [:]
    private var idToAction: [UInt32: ShortcutAction] = [:]
    private var eventHandlerRef: EventHandlerRef?
    private var cgEventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var globalCocoaMonitor: Any?
    private var lastAlertTime: Date = .distantPast

    public init(defaults: UserDefaults = .standard, installSystemHooks: Bool = true) {
        self.defaults = defaults
        loadSavedOrDefaultBindings()
        if installSystemHooks {
            installCarbonEventHandler()
            refreshRegistrationsAndConflicts()
            installConflictKeypressObserver()
        }
    }

    public func combo(for action: ShortcutAction) -> KeyCombo? {
        bindings[action]
    }

    public func setCombo(_ combo: KeyCombo?, for action: ShortcutAction) {
        if let combo {
            // Remove duplicate binding within LShot itself
            for (otherAction, existing) in bindings where otherAction != action && existing == combo {
                bindings.removeValue(forKey: otherAction)
            }
            bindings[action] = combo
        } else {
            bindings.removeValue(forKey: action)
        }
        persistBindings()
        refreshRegistrationsAndConflicts()
    }

    public func resetToDefaults() {
        var fresh: [ShortcutAction: KeyCombo] = [:]
        for action in ShortcutAction.allCases {
            if let def = action.defaultKeyCombo {
                fresh[action] = def
            }
        }
        bindings = fresh
        persistBindings()
        refreshRegistrationsAndConflicts()
    }

    /// Re-evaluates system `symbolichotkeys` and Carbon `RegisterEventHotKey` conflicts without popping startup dialogs.
    public func refreshRegistrationsAndConflicts() {
        unregisterAllCarbonHotkeys()
        activeConflicts.removeAll()
        idToAction.removeAll()

        let systemOccupied = SymbolicHotkeysInspector.loadSystemOccupiedCombos()
        let signature: OSType = 0x4C534854 // 'LSHT'

        for (index, action) in ShortcutAction.allCases.enumerated() {
            guard let combo = bindings[action] else { continue }

            // Check 1: macOS system screenshot symbolic hotkeys
            if systemOccupied.contains(combo) {
                activeConflicts[action] = .macOSSystemScreenshot
                // Do NOT bind Carbon hotkey on top of a conflicted system shortcut—let on-press guard alert the user!
                continue
            }

            // Check 2: Carbon RegisterEventHotKey against third-party apps
            let hotKeyID = EventHotKeyID(signature: signature, id: UInt32(index + 1))
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                combo.keyCode,
                combo.modifiers.carbonFlags,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == OSStatus(eventHotKeyExistsErr) || status != noErr || ref == nil {
                activeConflicts[action] = .thirdPartyApplication
            } else if let ref {
                let uid = UInt32(index + 1)
                registeredRefs[uid] = ref
                idToAction[uid] = action
            }
        }
    }

    // MARK: - Conflict Alert Presentation (ADR-12)

    public func presentConflictAlert(for action: ShortcutAction, combo: KeyCombo, source: ShortcutConflictSource) {
        let now = Date()
        guard now.timeIntervalSince(lastAlertTime) > 0.6 else { return }
        lastAlertTime = now

        let l10n = LocalizationManager.shared
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = l10n.tr(.conflictAlertTitle)
        switch source {
        case .macOSSystemScreenshot:
            alert.informativeText = l10n.tr(.conflictAlertMessageSystemFormat, combo.displayString)
        case .thirdPartyApplication:
            alert.informativeText = l10n.tr(.conflictAlertMessageAppFormat, combo.displayString)
        }
        alert.addButton(withTitle: l10n.tr(.actionOpenSystemSettings))
        alert.addButton(withTitle: l10n.tr(.actionOpenShortcutSettings))
        alert.addButton(withTitle: l10n.tr(.actionClose))

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        } else if response == .alertSecondButtonReturn {
            onOpenShortcutSettingsRequested?()
        }
    }

    // MARK: - Private Hooks

    private func loadSavedOrDefaultBindings() {
        let translateMigratedKey = "com.lshot.shortcuts.captureTranslateDefaultV1Migrated"
        if let data = defaults.data(forKey: storageKey),
           var decoded = try? JSONDecoder().decode([ShortcutAction: KeyCombo].self, from: data) {
            if !defaults.bool(forKey: translateMigratedKey) {
                if decoded[.captureTranslate] == nil,
                   let def = ShortcutAction.captureTranslate.defaultKeyCombo,
                   !decoded.values.contains(def) {
                    decoded[.captureTranslate] = def
                }
                defaults.set(true, forKey: translateMigratedKey)
                self.bindings = decoded
                persistBindings()
            } else {
                self.bindings = decoded
            }
        } else {
            var initial: [ShortcutAction: KeyCombo] = [:]
            for action in ShortcutAction.allCases {
                if let def = action.defaultKeyCombo {
                    initial[action] = def
                }
            }
            defaults.set(true, forKey: translateMigratedKey)
            self.bindings = initial
        }
    }

    private func persistBindings() {
        if let data = try? JSONEncoder().encode(bindings) {
            defaults.set(data, forKey: storageKey)
        }
    }

    private func unregisterAllCarbonHotkeys() {
        for (_, ref) in registeredRefs {
            UnregisterEventHotKey(ref)
        }
        registeredRefs.removeAll()
    }

    private func installCarbonEventHandler() {
        guard eventHandlerRef == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hkID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard err == noErr else { return err }
                let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    manager.handleCarbonHotKeyFired(id: hkID.id)
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )
    }

    private func handleCarbonHotKeyFired(id: UInt32) {
        // Re-check symbolic hotkeys dynamically in case user just toggled macOS system shortcuts
        let systemOccupied = SymbolicHotkeysInspector.loadSystemOccupiedCombos()
        guard let action = idToAction[id], let combo = bindings[action] else { return }
        if systemOccupied.contains(combo) {
            activeConflicts[action] = .macOSSystemScreenshot
            presentConflictAlert(for: action, combo: combo, source: .macOSSystemScreenshot)
            return
        }
        onActionTriggered?(action)
    }

    /// Upgrades from the Cocoa fallback monitor to a passive `CGEventTap` once Input Monitoring is granted.
    public func reinstallConflictKeypressObserverIfNeeded() {
        guard cgEventTap == nil, CGPreflightListenEventAccess() else { return }
        if let mon = globalCocoaMonitor {
            NSEvent.removeMonitor(mon)
            globalCocoaMonitor = nil
        }
        installConflictKeypressObserver()
    }

    /// Installs passive `CGEventTap` (.listenOnly) + Cocoa fallback so pressing a shortcut that failed registration
    /// due to conflict STILL triggers the immediate blocking conflict alert at capture time!
    /// Guards `CGEvent.tapCreate` with `CGPreflightListenEventAccess()` so startup does not trigger an unsolicited
    /// Input Monitoring prompt before the first-launch permission wizard appears.
    private func installConflictKeypressObserver() {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)

        if CGPreflightListenEventAccess(),
           let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, cgEvent, userInfo -> Unmanaged<CGEvent>? in
                if type == .keyDown, let userInfo {
                    let keyCode = UInt32(cgEvent.getIntegerValueField(.keyboardEventKeycode))
                    let mods = KeyCombo.Modifiers(cgEventFlags: cgEvent.flags)
                    let pressed = KeyCombo(keyCode: keyCode, modifiers: mods)
                    let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userInfo).takeUnretainedValue()
                    Task { @MainActor in
                        manager.inspectKeypressForConflict(pressed)
                    }
                }
                return Unmanaged.passUnretained(cgEvent)
            },
            userInfo: selfPtr
        ) {
            self.cgEventTap = tap
            let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            self.runLoopSource = src
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        } else {
            // Fallback passive monitor when Input Monitoring permission isn't granted yet
            globalCocoaMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let pressed = KeyCombo(
                    keyCode: UInt32(event.keyCode),
                    modifiers: .init(cocoaFlags: event.modifierFlags)
                )
                Task { @MainActor in
                    self?.inspectKeypressForConflict(pressed)
                }
            }
        }
    }

    private func inspectKeypressForConflict(_ pressed: KeyCombo) {
        // Only care about combinations containing at least Command/Control/Option
        guard pressed.modifiers.command || pressed.modifiers.control || pressed.modifiers.option else { return }

        // Dynamically re-verify against live symbolichotkeys if pressed matches any bound shortcut
        for (action, combo) in bindings where combo == pressed {
            if let existingConflict = activeConflicts[action] {
                presentConflictAlert(for: action, combo: combo, source: existingConflict)
                return
            }
            if SymbolicHotkeysInspector.loadSystemOccupiedCombos().contains(combo) {
                activeConflicts[action] = .macOSSystemScreenshot
                presentConflictAlert(for: action, combo: combo, source: .macOSSystemScreenshot)
                return
            }
        }
    }
}
