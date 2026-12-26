import Foundation
import AppKit
import SwiftUI
import LShotCore
import LShotCapture
import LShotAutomation

/// First-launch 3-step permission setup wizard controller with 1s live grant polling,
/// Screen & System Audio Recording auto-verification, and 3-stage zero-stutter 12-language switching.
@MainActor
public final class OnboardingWizardController: NSObject, ObservableObject, NSWindowDelegate {
    public static let shared = OnboardingWizardController()

    @Published public var currentStep: OnboardingStep = .welcome
    @Published public var didRequestCurrent: Bool = false

    private var window: NSWindow?
    private var pollTimer: Timer?
    private var advancePending: Bool = false
    private var langObserver: Any?

    public var isWindowVisible: Bool {
        window?.isVisible == true
    }

    public override init() {
        super.init()
        langObserver = NotificationCenter.default.addObserver(
            forName: .lshotLanguageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshWindowTitle()
            }
        }
    }

    /// Evaluates launch rules and presents the wizard when first launch, pending restart-resume, or missing Screen Recording.
    public func presentAtLaunchIfNeeded() {
        let defaults = UserDefaults.standard
        let hasShownBefore = defaults.bool(forKey: OnboardingFlowPolicy.hasShownKey)
        let pendingResume: OnboardingStep? = (defaults.object(forKey: OnboardingFlowPolicy.resumeStepKey) as? Int)
            .flatMap { OnboardingStep(rawValue: $0) }

        PermissionCoordinator.shared.refreshStatuses()
        let snapshot = PermissionCoordinator.shared.snapshot

        guard OnboardingFlowPolicy.shouldPresentAtLaunch(
            hasShownBefore: hasShownBefore,
            hasScreenRecording: snapshot.screenRecording,
            pendingResume: pendingResume
        ) else {
            return
        }

        let startStep = OnboardingFlowPolicy.initialStep(
            hasShownBefore: hasShownBefore,
            pendingResume: pendingResume,
            snapshot: snapshot
        )
        defaults.removeObject(forKey: OnboardingFlowPolicy.resumeStepKey)
        defaults.set(true, forKey: OnboardingFlowPolicy.hasShownKey)
        show(step: startStep)
    }

    public func show(step: OnboardingStep) {
        resetPerStepFlags()
        currentStep = step
        if step == .screenRecording && !PermissionCoordinator.shared.hasScreenRecording {
            ScreenRecordingGrantMonitor.shared.start()
        }

        if let existing = window {
            refreshWindowTitle()
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            startPolling()
            return
        }

        let win = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 640, height: 560),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.titlebarAppearsTransparent = true
        win.title = LocalizationManager.shared.tr(.onboardingWindowTitle)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = NSHostingView(rootView: OnboardingWizardRootView(controller: self))
        win.center()
        self.window = win

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        startPolling()
    }

    public func getStarted() {
        PermissionCoordinator.shared.refreshStatuses()
        resetPerStepFlags()
        currentStep = OnboardingFlowPolicy.nextStep(after: .welcome, snapshot: PermissionCoordinator.shared.snapshot)
        if currentStep == .screenRecording && !PermissionCoordinator.shared.hasScreenRecording {
            ScreenRecordingGrantMonitor.shared.start()
        }
    }

    public func grantCurrent() {
        didRequestCurrent = true
        let perms = PermissionCoordinator.shared

        if currentStep == .screenRecording {
            _ = perms.requestScreenRecording()
            if !perms.hasScreenRecording {
                ScreenRecordingGrantMonitor.shared.start()
            }
        }

        perms.refreshStatuses()
        handlePollTick()
    }

    public func advance() {
        PermissionCoordinator.shared.refreshStatuses()
        let next = OnboardingFlowPolicy.nextStep(after: currentStep, snapshot: PermissionCoordinator.shared.snapshot)
        resetPerStepFlags()
        currentStep = next
    }

    public func goBack() {
        let prev = OnboardingFlowPolicy.previousStep(before: currentStep)
        resetPerStepFlags()
        currentStep = prev
    }

    public func skip() {
        guard currentStep.isPermissionStep && !currentStep.isRequired else { return }
        advance()
    }

    public func finish() {
        GlobalHotkeyManager.shared.reinstallConflictKeypressObserverIfNeeded()
        stopPolling()
        window?.close()
    }

    public func applyLanguageSwitch(to newLanguage: SupportedLanguage) {
        guard newLanguage != LocalizationManager.shared.currentLanguage else { return }
        LocalizationManager.shared.setLanguage(newLanguage)
        refreshWindowTitle()
    }

    public func windowWillClose(_ notification: Notification) {
        stopPolling()
    }

    // MARK: - Polling & Helpers

    private func startPolling() {
        stopPolling()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.handlePollTick()
            }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func handlePollTick() {
        let perms = PermissionCoordinator.shared
        let hadInputMonitoring = perms.hasInputMonitoring
        perms.refreshStatuses()

        if !hadInputMonitoring && perms.hasInputMonitoring {
            GlobalHotkeyManager.shared.reinstallConflictKeypressObserverIfNeeded()
        }

        if currentStep.isPermissionStep && perms.snapshot.isGranted(currentStep) && !advancePending {
            advancePending = true
            let stepAtGrant = currentStep
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, self.currentStep == stepAtGrant else { return }
                self.advance()
            }
        }
    }

    private func resetPerStepFlags() {
        didRequestCurrent = false
        advancePending = false
    }

    private func refreshWindowTitle() {
        window?.title = LocalizationManager.shared.tr(.onboardingWindowTitle)
    }
}

// MARK: - Root SwiftUI Wizard View

private struct OnboardingWizardRootView: View {
    @ObservedObject var controller: OnboardingWizardController
    @ObservedObject private var l10n = LocalizationManager.shared
    @ObservedObject private var perms = PermissionCoordinator.shared

    var body: some View {
        let _ = l10n.revision
        VStack(spacing: 0) {
            stepDotsHeader
                .padding(.top, 34)
                .padding(.bottom, 16)

            ZStack {
                pageContent
                    .id(controller.currentStep)
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .trailing).combined(with: .opacity),
                            removal: .move(edge: .leading).combined(with: .opacity)
                        )
                    )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .animation(.spring(response: 0.28, dampingFraction: 0.85), value: controller.currentStep)

            Divider()

            bottomActionBar
                .padding(.horizontal, 28)
                .padding(.vertical, 16)
        }
        .frame(width: 640, height: 560)
    }

    // MARK: - Step Dots Header

    private var stepDotsHeader: some View {
        HStack(spacing: 8) {
            ForEach(OnboardingStep.allCases, id: \.self) { step in
                let isCurrent = (step == controller.currentStep)
                let isCompleted = step.rawValue < controller.currentStep.rawValue
                Circle()
                    .fill(isCurrent ? Color.accentColor : (isCompleted ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.16)))
                    .frame(width: isCurrent ? 9 : 7, height: isCurrent ? 9 : 7)
                    .animation(.spring(response: 0.2, dampingFraction: 0.85), value: controller.currentStep)
            }
        }
    }

    // MARK: - Page Router

    @ViewBuilder
    private var pageContent: some View {
        switch controller.currentStep {
        case .welcome:
            welcomePage
        case .screenRecording:
            permissionPage(
                step: .screenRecording,
                symbol: "rectangle.dashed.badge.record",
                tint: .blue,
                titleKey: .permScreenRecordingTitle,
                descKey: .permScreenRecordingDesc,
                granted: perms.hasScreenRecording
            )
        case .done:
            donePage
        }
    }

    // MARK: - Page 1: Welcome

    private var welcomePage: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 4)

            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 96, height: 96)
                .shadow(color: .black.opacity(0.18), radius: 12, y: 6)

            VStack(spacing: 8) {
                Text(l10n.tr(.onboardingWelcomeTitle))
                    .font(.system(size: 26, weight: .bold))
                Text(l10n.tr(.onboardingWelcomeSubtitle))
                    .font(.system(size: 13.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }

            HStack(spacing: 12) {
                Text(l10n.tr(.settingsLanguageLabel))
                    .font(.system(size: 13, weight: .medium))
                NativeDeferredPopUpButton(
                    options: SupportedLanguage.allCases.map {
                        .item($0, title: "\($0.nativeDisplayName) (\($0.rawValue))")
                    },
                    selection: l10n.currentLanguage,
                    fixedWidth: 240
                ) { chosenLanguage in
                    controller.applyLanguageSwitch(to: chosenLanguage)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))

            HStack(spacing: 6) {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(.green)
                Text(l10n.tr(.aboutOfflinePrivacyBadge))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 4)

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 36)
    }

    // MARK: - Pages 2–6: Permission Step with Animated Walkthrough

    private func permissionPage(
        step: OnboardingStep,
        symbol: String,
        tint: Color,
        titleKey: L10nKey,
        descKey: L10nKey,
        granted: Bool
    ) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 36, height: 36)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                Text(l10n.tr(titleKey))
                    .font(.system(size: 21, weight: .bold))

                Text(l10n.tr(step.isRequired ? .onboardingRequiredBadge : .onboardingOptionalBadge))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(step.isRequired ? .red : .secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(
                        step.isRequired ? Color.red.opacity(0.14) : Color.primary.opacity(0.08),
                        in: Capsule()
                    )
            }

            Text(l10n.tr(descKey))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
                .fixedSize(horizontal: false, vertical: true)

            SettingsToggleMockView(permissionTitle: l10n.tr(titleKey))
                .padding(.top, 4)

            statusSection(step: step, granted: granted)
                .frame(minHeight: 54)

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 32)
    }

    @ViewBuilder
    private func statusSection(step: OnboardingStep, granted: Bool) -> some View {
        if granted {
            HStack(spacing: 7) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.green)
                Text(l10n.tr(.onboardingGranted))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.green)
            }
            .transition(.scale.combined(with: .opacity))
        } else if controller.didRequestCurrent {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(l10n.tr(.onboardingWaitingForGrant))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            .transition(.opacity)
        } else {
            EmptyView()
        }
    }

    // MARK: - Page 7: Done Summary & Live Shortcuts

    private var donePage: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 42))
                    .foregroundStyle(.green)
                Text(l10n.tr(.onboardingDoneTitle))
                    .font(.system(size: 23, weight: .bold))
                Text(l10n.tr(.onboardingDoneSubtitle))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }

            // 3 common shortcut hints using live bindings
            VStack(spacing: 6) {
                shortcutHintRow(.captureFullscreen)
                shortcutHintRow(.captureArea)
                shortcutHintRow(.allInOne)
            }
            .padding(12)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))

            // Required permission summary row
            VStack(spacing: 6) {
                permissionSummaryRow(titleKey: .permScreenRecordingTitle, granted: perms.hasScreenRecording)
            }
            .padding(12)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 1))

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 40)
    }

    private func shortcutHintRow(_ action: ShortcutAction) -> some View {
        HStack {
            Text(l10n.tr(action.titleKey))
                .font(.system(size: 12.5, weight: .medium))
            Spacer()
            Text(GlobalHotkeyManager.shared.combo(for: action)?.displayString ?? l10n.tr(.shortcutUnbound))
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
        }
    }

    private func permissionSummaryRow(titleKey: L10nKey, granted: Bool) -> some View {
        HStack(spacing: 8) {
            Text(l10n.tr(titleKey))
                .font(.system(size: 12.5, weight: .medium))
            Spacer()
            if granted {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                    Text(l10n.tr(.onboardingGranted))
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.green)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "minus.circle")
                    Text(l10n.tr(.onboardingSkippedStatus))
                }
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Bottom Action Bar

    private var bottomActionBar: some View {
        let step = controller.currentStep
        let isGranted = perms.snapshot.isGranted(step)

        return HStack(spacing: 12) {
            if step != .welcome && step != .done {
                Button(l10n.tr(.onboardingBack)) {
                    controller.goBack()
                }
                .buttonStyle(.bordered)
            }

            Spacer()

            if step.isPermissionStep && !step.isRequired && !isGranted {
                Button(l10n.tr(.onboardingSkip)) {
                    controller.skip()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }

            switch step {
            case .welcome:
                Button(l10n.tr(.onboardingGetStarted)) {
                    controller.getStarted()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

            case .done:
                Button(l10n.tr(.onboardingStartUsing)) {
                    controller.finish()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

            default:
                if isGranted {
                    Button(l10n.tr(.onboardingNext)) {
                        controller.advance()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else {
                    Button(l10n.tr(.onboardingGrantAccess)) {
                        controller.grantCurrent()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
        }
    }
}

// MARK: - Animated Mini System Settings Walkthrough Mockup

private struct SettingsToggleMockView: View {
    let permissionTitle: String
    @ObservedObject private var l10n = LocalizationManager.shared

    @State private var pointerAtToggle = false
    @State private var isToggleOn = false
    @State private var isClicking = false

    var body: some View {
        let _ = l10n.revision
        ZStack(alignment: .topLeading) {
            HStack(spacing: 0) {
                // Faux macOS System Settings Sidebar
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 5) {
                        Circle().fill(Color.red.opacity(0.75)).frame(width: 7, height: 7)
                        Circle().fill(Color.yellow.opacity(0.75)).frame(width: 7, height: 7)
                        Circle().fill(Color.green.opacity(0.75)).frame(width: 7, height: 7)
                    }
                    .padding(.bottom, 6)

                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.primary.opacity(0.08))
                        .frame(height: 10)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.primary.opacity(0.06))
                        .frame(width: 78, height: 10)

                    HStack(spacing: 5) {
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.white)
                            .frame(width: 16, height: 16)
                            .background(Color.blue, in: RoundedRectangle(cornerRadius: 4))
                        Text(l10n.tr(.onboardingMockPrivacySecurity))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 6))

                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.primary.opacity(0.06))
                        .frame(width: 86, height: 10)
                    Spacer()
                }
                .padding(12)
                .frame(width: 146)
                .background(Color.primary.opacity(0.04))

                Divider()

                // Right Content Column
                VStack(alignment: .leading, spacing: 10) {
                    Text(permissionTitle)
                        .font(.system(size: 12.5, weight: .bold))
                        .lineLimit(1)

                    VStack(spacing: 7) {
                        placeholderAppRow(barWidth: 74)
                        Divider()
                        lshotToggleRow
                        Divider()
                        placeholderAppRow(barWidth: 58)
                    }
                    .padding(10)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8))

                    Spacer(minLength: 0)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 430, height: 174)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
            .shadow(color: .black.opacity(0.12), radius: 10, y: 4)

            // Animated pointer gliding from bottom-left onto the LShot toggle
            Image(systemName: "cursorarrow")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.primary)
                .shadow(color: .black.opacity(0.32), radius: 2, y: 1)
                .scaleEffect(isClicking ? 0.84 : 1.0)
                .offset(
                    x: pointerAtToggle ? 388 : 210,
                    y: pointerAtToggle ? 94 : 148
                )
        }
        .frame(width: 430, height: 174)
        .task(id: permissionTitle) {
            while !Task.isCancelled {
                pointerAtToggle = false
                isToggleOn = false
                isClicking = false
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard !Task.isCancelled else { break }

                withAnimation(.easeInOut(duration: 0.9)) {
                    pointerAtToggle = true
                }
                try? await Task.sleep(nanoseconds: 950_000_000)
                guard !Task.isCancelled else { break }

                withAnimation(.spring(response: 0.22, dampingFraction: 0.65)) {
                    isClicking = true
                }
                try? await Task.sleep(nanoseconds: 140_000_000)
                guard !Task.isCancelled else { break }

                withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                    isClicking = false
                    isToggleOn = true
                }
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled else { break }

                withAnimation(.easeInOut(duration: 0.4)) {
                    pointerAtToggle = false
                    isToggleOn = false
                }
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
        }
    }

    private func placeholderAppRow(barWidth: CGFloat) -> some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.primary.opacity(0.14))
                .frame(width: 20, height: 20)
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.primary.opacity(0.12))
                .frame(width: barWidth, height: 9)
            Spacer()
            Capsule()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 28, height: 15)
        }
    }

    private var lshotToggleRow: some View {
        HStack(spacing: 9) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 20, height: 20)
            Text(l10n.tr(.appName))
                .font(.system(size: 12, weight: .semibold))
            Spacer()
            ZStack(alignment: isToggleOn ? .trailing : .leading) {
                Capsule()
                    .fill(isToggleOn ? Color.accentColor : Color.primary.opacity(0.22))
                    .frame(width: 30, height: 16)
                Circle()
                    .fill(Color.white)
                    .frame(width: 12, height: 12)
                    .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                    .padding(2)
            }
        }
    }
}

// MARK: - Animated macOS Allow System Alert Mockup (Microphone & Camera)

private struct AllowDialogMockView: View {
    let prompt: String
    @ObservedObject private var l10n = LocalizationManager.shared

    @State private var pointerAtAllow = false
    @State private var isAllowPressed = false

    var body: some View {
        let _ = l10n.revision
        ZStack(alignment: .topLeading) {
            VStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 44, height: 44)
                    .shadow(color: .black.opacity(0.18), radius: 5, y: 2)

                Text(prompt)
                    .font(.system(size: 12.5, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 260)

                HStack(spacing: 10) {
                    Text(l10n.tr(.onboardingMockDontAllow))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))

                    Text(l10n.tr(.onboardingMockAllow))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(
                            isAllowPressed ? Color.accentColor.opacity(0.75) : Color.accentColor,
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .scaleEffect(isAllowPressed ? 0.96 : 1.0)
                }
                .frame(width: 228)
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 18)
            .frame(width: 300, height: 162)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
            .shadow(color: .black.opacity(0.15), radius: 14, y: 6)
            .frame(width: 430, height: 174)

            Image(systemName: "cursorarrow")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.primary)
                .shadow(color: .black.opacity(0.32), radius: 2, y: 1)
                .scaleEffect(isAllowPressed ? 0.84 : 1.0)
                .offset(
                    x: pointerAtAllow ? 286 : 138,
                    y: pointerAtAllow ? 132 : 156
                )
        }
        .frame(width: 430, height: 174)
        .task(id: prompt) {
            while !Task.isCancelled {
                pointerAtAllow = false
                isAllowPressed = false
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard !Task.isCancelled else { break }

                withAnimation(.easeInOut(duration: 0.9)) {
                    pointerAtAllow = true
                }
                try? await Task.sleep(nanoseconds: 950_000_000)
                guard !Task.isCancelled else { break }

                withAnimation(.spring(response: 0.22, dampingFraction: 0.65)) {
                    isAllowPressed = true
                }
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { break }

                withAnimation(.spring(response: 0.25, dampingFraction: 0.72)) {
                    isAllowPressed = false
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { break }

                withAnimation(.easeInOut(duration: 0.4)) {
                    pointerAtAllow = false
                }
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
        }
    }
}
