import Foundation

public enum OnboardingStep: Int, CaseIterable, Codable, Sendable {
    case welcome
    case screenRecording
    case done

    public var isPermissionStep: Bool {
        self == .screenRecording
    }

    public var isRequired: Bool {
        self == .screenRecording
    }
}

public struct OnboardingPermissionSnapshot: Equatable, Sendable {
    public var screenRecording: Bool
    public var accessibility: Bool
    public var inputMonitoring: Bool
    public var microphone: Bool
    public var camera: Bool

    public init(
        screenRecording: Bool = false,
        accessibility: Bool = false,
        inputMonitoring: Bool = false,
        microphone: Bool = false,
        camera: Bool = false
    ) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.inputMonitoring = inputMonitoring
        self.microphone = microphone
        self.camera = camera
    }

    public func isGranted(_ step: OnboardingStep) -> Bool {
        switch step {
        case .welcome, .done:
            return true
        case .screenRecording:
            return screenRecording
        }
    }
}

/// Pure, deterministic launch & navigation policy for LShot's first-launch 3-step permission setup wizard.
public enum OnboardingFlowPolicy {
    public static let hasShownKey = "com.lshot.onboarding.hasShown"
    public static let resumeStepKey = "com.lshot.onboarding.resumeStep"

    public static func shouldPresentAtLaunch(
        hasShownBefore: Bool,
        hasScreenRecording: Bool,
        pendingResume: OnboardingStep?
    ) -> Bool {
        pendingResume != nil || !hasShownBefore || !hasScreenRecording
    }

    public static func initialStep(
        hasShownBefore: Bool,
        pendingResume: OnboardingStep?,
        snapshot: OnboardingPermissionSnapshot
    ) -> OnboardingStep {
        if let resume = pendingResume {
            return resume
        }
        if !hasShownBefore {
            return .welcome
        }
        for step in OnboardingStep.allCases where step.isPermissionStep {
            if !snapshot.isGranted(step) {
                return step
            }
        }
        return .done
    }

    public static func nextStep(
        after current: OnboardingStep,
        snapshot: OnboardingPermissionSnapshot
    ) -> OnboardingStep {
        guard current != .done else { return .done }
        for step in OnboardingStep.allCases where step.rawValue > current.rawValue && step.isPermissionStep {
            if !snapshot.isGranted(step) {
                return step
            }
        }
        return .done
    }

    public static func previousStep(before current: OnboardingStep) -> OnboardingStep {
        let prevRaw = max(OnboardingStep.welcome.rawValue, current.rawValue - 1)
        return OnboardingStep(rawValue: prevRaw) ?? .welcome
    }
}
