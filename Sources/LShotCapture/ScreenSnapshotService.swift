import Foundation
import CoreGraphics
import CoreImage
import CoreMedia
import AppKit
import ScreenCaptureKit
import LShotCore
import LShotGraphics

public struct WindowCandidate: Identifiable, Sendable {
    public let windowID: CGWindowID
    public let frameInQuartzScreen: CGRect
    public let title: String
    public let appName: String
    public let bundleID: String
    public let pid: pid_t
    public let layer: Int

    public var id: CGWindowID { windowID }
}

public struct DisplaySnapshot: Sendable {
    public let displayID: CGDirectDisplayID
    public let cocoaFrame: CGRect
    public let quartzFrame: CGRect
    public let backingScale: Double
    public let image: CGImage
}

public struct DualLayerWindowCaptureResult: Sendable {
    public let compositeDesktopImage: CGImage
    public let isolatedTransparentWindowImage: CGImage
    public let styledPreviewImage: CGImage
    public let appName: String
    public let bundleID: String
    public let windowTitle: String
    public let backingScale: Double
    public let omitShadow: Bool
}

public enum CaptureEngineError: Error, LocalizedError {
    case permissionDenied
    case displayNotFound
    case windowNotFound
    case invalidSelection

    public var errorDescription: String? {
        switch self {
        case .permissionDenied: return "Screen Recording permission is required."
        case .displayNotFound: return "No active display matched the target region."
        case .windowNotFound: return "Target window is no longer available."
        case .invalidSelection: return "Selected capture area is empty."
        }
    }
}

/// High-performance `ScreenCaptureKit` capture engine supporting zero-latency frozen display snapshots,
/// Retina `@2x` region/fullscreen captures, and simultaneous dual-layer window captures.
public final class ScreenSnapshotService: @unchecked Sendable {
    public static let shared = ScreenSnapshotService()

    public init() {}

    /// Converts Cocoa global screen coordinates (origin bottom-left of primary screen)
    /// into Quartz/ScreenCaptureKit global coordinates (origin top-left of primary screen).
    public static func cocoaToQuartzRect(_ cocoaRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: cocoaRect.origin.x,
            y: primaryScreenHeight - cocoaRect.origin.y - cocoaRect.height,
            width: cocoaRect.width,
            height: cocoaRect.height
        )
    }

    public static func quartzToCocoaRect(_ quartzRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: quartzRect.origin.x,
            y: primaryScreenHeight - quartzRect.origin.y - quartzRect.height,
            width: quartzRect.width,
            height: quartzRect.height
        )
    }

    @MainActor
    public static var primaryScreenHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? 1080
    }

    /// Warms up ScreenCaptureKit XPC (`replayd`) and DisplayP3 bitmap conversion in the background after launch
    /// so the very first user-triggered capture opens instantaneously without a cold-start hitch.
    public func prewarmCapturePipeline() async {
        _ = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        await Task.detached(priority: .utility) {
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            if let ctx = CGContext(
                data: nil,
                width: 2,
                height: 2,
                bitsPerComponent: 8,
                bytesPerRow: 8,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), let img = ctx.makeImage() {
                _ = ImageExporter.normalizeToSDR(img)
            }
        }.value
    }

    /// Single-pass capture of all display snapshots AND visible window candidates using one shared `SCShareableContent` query,
    /// normalizing display buffers off the main actor for zero UI hitching.
    public func captureDisplaySnapshotsAndWindows(
        includeCursor: Bool = false,
        excludingBundleID: String? = Bundle.main.bundleIdentifier,
        excludingPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) async throws -> (snapshots: [DisplaySnapshot], windows: [WindowCandidate]) {
        let primaryH = await MainActor.run { Self.primaryScreenHeight }
        let screenInfos: [(CGDirectDisplayID, CGRect, Double)] = await MainActor.run {
            NSScreen.screens.compactMap { screen in
                guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return nil
                }
                return (CGDirectDisplayID(num.uint32Value), screen.frame, Double(screen.backingScaleFactor))
            }
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let excludedApps = content.applications.filter { app in
            guard let excludingBundleID else { return false }
            return app.bundleIdentifier == excludingBundleID
        }

        let candidates: [WindowCandidate] = content.windows.compactMap { win -> WindowCandidate? in
            guard win.isOnScreen,
                  let app = win.owningApplication,
                  app.processID != excludingPID,
                  win.windowLayer >= 0,
                  win.windowLayer < 25,
                  win.frame.width >= 48,
                  win.frame.height >= 48 else {
                return nil
            }
            if app.bundleIdentifier == "com.apple.finder" && (win.title ?? "").isEmpty && win.windowLayer == 0 {
                // Keep normal Finder windows (which have folder titles), skip untitled desktop backdrop window if any
            }
            return WindowCandidate(
                windowID: win.windowID,
                frameInQuartzScreen: win.frame,
                title: win.title ?? "",
                appName: app.applicationName,
                bundleID: app.bundleIdentifier,
                pid: app.processID,
                layer: win.windowLayer
            )
        }

        var results: [DisplaySnapshot] = []
        for (displayID, cocoaFrame, scale) in screenInfos {
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else { continue }
            let filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.width = Int(round(cocoaFrame.width * scale))
            cfg.height = Int(round(cocoaFrame.height * scale))
            cfg.showsCursor = includeCursor
            cfg.scalesToFit = false
            cfg.capturesAudio = false

            let raw = try await captureSingleFrame(contentFilter: filter, configuration: cfg)
            let normalized = await Task.detached(priority: .userInitiated) {
                ImageExporter.normalizeToSDR(raw)
            }.value
            let quartzFrame = Self.cocoaToQuartzRect(cocoaFrame, primaryScreenHeight: primaryH)
            results.append(DisplaySnapshot(
                displayID: displayID,
                cocoaFrame: cocoaFrame,
                quartzFrame: quartzFrame,
                backingScale: scale,
                image: normalized
            ))
        }

        if results.isEmpty {
            throw CaptureEngineError.displayNotFound
        }
        return (results, candidates)
    }

    /// Captures all connected displays simultaneously to provide a zero-latency frozen backdrop for interactive selection.
    public func captureAllDisplaySnapshots(
        includeCursor: Bool = false,
        excludingBundleID: String? = Bundle.main.bundleIdentifier
    ) async throws -> [DisplaySnapshot] {
        let primaryH = await MainActor.run { Self.primaryScreenHeight }
        let screenInfos: [(CGDirectDisplayID, CGRect, Double)] = await MainActor.run {
            NSScreen.screens.compactMap { screen in
                guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return nil
                }
                return (CGDirectDisplayID(num.uint32Value), screen.frame, Double(screen.backingScaleFactor))
            }
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let excludedApps = content.applications.filter { app in
            guard let excludingBundleID else { return false }
            return app.bundleIdentifier == excludingBundleID
        }

        var results: [DisplaySnapshot] = []
        for (displayID, cocoaFrame, scale) in screenInfos {
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else { continue }
            let filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.width = Int(round(cocoaFrame.width * scale))
            cfg.height = Int(round(cocoaFrame.height * scale))
            cfg.showsCursor = includeCursor
            cfg.scalesToFit = false
            cfg.capturesAudio = false

            let raw = try await captureSingleFrame(contentFilter: filter, configuration: cfg)
            let normalized = ImageExporter.normalizeToSDR(raw)
            let quartzFrame = Self.cocoaToQuartzRect(cocoaFrame, primaryScreenHeight: primaryH)
            results.append(DisplaySnapshot(
                displayID: displayID,
                cocoaFrame: cocoaFrame,
                quartzFrame: quartzFrame,
                backingScale: scale,
                image: normalized
            ))
        }

        if results.isEmpty {
            throw CaptureEngineError.displayNotFound
        }
        return results
    }

    /// Lists visible inspectable application windows sorted front-to-back for interactive Window Hover selection.
    public func listVisibleWindowCandidates(excludingPID: pid_t = ProcessInfo.processInfo.processIdentifier) async throws -> [WindowCandidate] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        return content.windows.compactMap { win -> WindowCandidate? in
            guard win.isOnScreen,
                  let app = win.owningApplication,
                  app.processID != excludingPID,
                  win.windowLayer >= 0,
                  win.windowLayer < 25, // Normal & floating app windows, skip status bar icons
                  win.frame.width >= 48,
                  win.frame.height >= 48 else {
                return nil
            }
            return WindowCandidate(
                windowID: win.windowID,
                frameInQuartzScreen: win.frame,
                title: win.title ?? "",
                appName: app.applicationName,
                bundleID: app.bundleIdentifier,
                pid: app.processID,
                layer: win.windowLayer
            )
        }
    }

    /// Crops a selected Cocoa global rectangle from a frozen `DisplaySnapshot` (or live screen if none provided).
    public func captureRegion(
        cocoaRect: CGRect,
        fromSnapshots snapshots: [DisplaySnapshot]? = nil,
        includeCursor: Bool = false
    ) async throws -> (image: CGImage, backingScale: Double) {
        guard cocoaRect.width >= 2 && cocoaRect.height >= 2 else {
            throw CaptureEngineError.invalidSelection
        }
        let activeSnapshots: [DisplaySnapshot]
        if let snapshots, !snapshots.isEmpty {
            activeSnapshots = snapshots
        } else {
            activeSnapshots = try await captureAllDisplaySnapshots(includeCursor: includeCursor)
        }

        // Pick display with largest intersection area
        guard let targetSnap = activeSnapshots.max(by: {
            $0.cocoaFrame.intersection(cocoaRect).area < $1.cocoaFrame.intersection(cocoaRect).area
        }) else {
            throw CaptureEngineError.displayNotFound
        }

        let clipped = cocoaRect.intersection(targetSnap.cocoaFrame)
        guard clipped.width >= 1 && clipped.height >= 1 else {
            throw CaptureEngineError.invalidSelection
        }

        // Convert Cocoa rect (bottom-left origin inside display) to CGImage top-left pixel rect
        let localX = (clipped.minX - targetSnap.cocoaFrame.minX) * targetSnap.backingScale
        let localTopY = (targetSnap.cocoaFrame.maxY - clipped.maxY) * targetSnap.backingScale
        let pxRect = CGRect(
            x: round(localX),
            y: round(localTopY),
            width: max(1, round(clipped.width * targetSnap.backingScale)),
            height: max(1, round(clipped.height * targetSnap.backingScale))
        )

        guard let cropped = targetSnap.image.cropping(to: pxRect) else {
            throw CaptureEngineError.invalidSelection
        }
        return (cropped, targetSnap.backingScale)
    }

    /// Dual-Layer Window Capture:
    /// Simultaneously captures (1) clean alpha-transparent isolated window (+ any attached same-PID popup menus/sheets)
    /// and (2) the desktop-composited region, plus renders a controllable parametric elevation shadow.
    public func captureWindowDualLayer(
        windowID: CGWindowID,
        omitShadow: Bool = false,
        includeCursor: Bool = false
    ) async throws -> DualLayerWindowCaptureResult {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let targetWindow = content.windows.first(where: { $0.windowID == windowID }) else {
            throw CaptureEngineError.windowNotFound
        }

        let pid = targetWindow.owningApplication?.processID ?? -1
        let appName = targetWindow.owningApplication?.applicationName ?? "Window"
        let bundleID = targetWindow.owningApplication?.bundleIdentifier ?? ""
        let title = targetWindow.title ?? appName

        // Detect attached floating child popups/menus/sheets from the same PID overlapping or near the target window
        let expandedTarget = targetWindow.frame.insetBy(dx: -48, dy: -48)
        let childPopups = content.windows.filter { w in
            w.windowID != targetWindow.windowID &&
            w.isOnScreen &&
            w.owningApplication?.processID == pid &&
            w.windowLayer > targetWindow.windowLayer &&
            w.windowLayer < 105 &&
            w.frame.intersects(expandedTarget)
        }

        // Determine matching display & Retina scale
        let primaryH = await MainActor.run { Self.primaryScreenHeight }
        let displayScales: [CGDirectDisplayID: (CGRect, Double)] = await MainActor.run {
            var map: [CGDirectDisplayID: (CGRect, Double)] = [:]
            for s in NSScreen.screens {
                if let num = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    map[CGDirectDisplayID(num.uint32Value)] = (s.frame, Double(s.backingScaleFactor))
                }
            }
            return map
        }

        let matchedDisplay = content.displays.max(by: {
            $0.frame.intersection(targetWindow.frame).area < $1.frame.intersection(targetWindow.frame).area
        }) ?? content.displays.first

        guard let scDisplay = matchedDisplay else {
            throw CaptureEngineError.displayNotFound
        }
        let scale = displayScales[scDisplay.displayID]?.1 ?? 2.0

        // Pass 1: Isolated transparent window layer (merges child popups if any exist)
        var unionQuartzFrame = targetWindow.frame
        for child in childPopups {
            unionQuartzFrame = unionQuartzFrame.union(child.frame)
        }

        let isolatedRaw: CGImage
        if childPopups.isEmpty {
            let winFilter = SCContentFilter(desktopIndependentWindow: targetWindow)
            let winCfg = SCStreamConfiguration()
            winCfg.width = max(1, Int(round(targetWindow.frame.width * scale)))
            winCfg.height = max(1, Int(round(targetWindow.frame.height * scale)))
            winCfg.showsCursor = includeCursor
            winCfg.scalesToFit = false
            if #available(macOS 14.0, *) {
                winCfg.ignoreShadowsSingleWindow = true
            }
            winCfg.backgroundColor = .clear
            isolatedRaw = try await captureSingleFrame(contentFilter: winFilter, configuration: winCfg)
        } else {
            let multiFilter = SCContentFilter(display: scDisplay, including: [targetWindow] + childPopups)
            let multiCfg = SCStreamConfiguration()
            multiCfg.sourceRect = CGRect(
                x: unionQuartzFrame.minX - scDisplay.frame.minX,
                y: unionQuartzFrame.minY - scDisplay.frame.minY,
                width: unionQuartzFrame.width,
                height: unionQuartzFrame.height
            )
            multiCfg.width = max(1, Int(round(unionQuartzFrame.width * scale)))
            multiCfg.height = max(1, Int(round(unionQuartzFrame.height * scale)))
            multiCfg.showsCursor = includeCursor
            multiCfg.scalesToFit = false
            multiCfg.backgroundColor = .clear
            isolatedRaw = try await captureSingleFrame(contentFilter: multiFilter, configuration: multiCfg)
        }
        let isolatedClean = ImageExporter.normalizeToSDR(isolatedRaw)

        // Pass 2: Original Desktop Composite Layer (with generous shadow/context margin)
        let contextPad: CGFloat = omitShadow ? 0 : 44
        let paddedQuartz = unionQuartzFrame.insetBy(dx: -contextPad, dy: -contextPad).intersection(scDisplay.frame)
        let selfApps = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let deskFilter = SCContentFilter(display: scDisplay, excludingApplications: selfApps, exceptingWindows: [])
        let deskCfg = SCStreamConfiguration()
        deskCfg.sourceRect = CGRect(
            x: paddedQuartz.minX - scDisplay.frame.minX,
            y: paddedQuartz.minY - scDisplay.frame.minY,
            width: max(1, paddedQuartz.width),
            height: max(1, paddedQuartz.height)
        )
        deskCfg.width = max(1, Int(round(paddedQuartz.width * scale)))
        deskCfg.height = max(1, Int(round(paddedQuartz.height * scale)))
        deskCfg.showsCursor = includeCursor
        deskCfg.scalesToFit = false
        let compositeRaw = try await captureSingleFrame(contentFilter: deskFilter, configuration: deskCfg)
        let compositeClean = ImageExporter.normalizeToSDR(compositeRaw)

        _ = primaryH // Used when mapping back if needed

        let styledPreview = omitShadow
            ? isolatedClean
            : Self.renderParametricWindowShadow(around: isolatedClean, scale: scale, shadowIntensity: 0.48)

        return DualLayerWindowCaptureResult(
            compositeDesktopImage: compositeClean,
            isolatedTransparentWindowImage: isolatedClean,
            styledPreviewImage: styledPreview,
            appName: appName,
            bundleID: bundleID,
            windowTitle: title,
            backingScale: scale,
            omitShadow: omitShadow
        )
    }

    /// Renders soft studio elevation drop shadow around an alpha-isolated window image.
    private func captureSingleFrame(
        contentFilter: SCContentFilter,
        configuration: SCStreamConfiguration
    ) async throws -> CGImage {
        if #available(macOS 14.0, *) {
            return try await SCScreenshotManager.captureImage(
                contentFilter: contentFilter,
                configuration: configuration
            )
        } else {
            return try await LegacySingleFrameStreamGrabber.capture(
                contentFilter: contentFilter,
                configuration: configuration
            )
        }
    }

    public static func renderParametricWindowShadow(
        around windowImage: CGImage,
        scale: Double,
        shadowIntensity: Double = 0.48
    ) -> CGImage {
        guard shadowIntensity > 0.01 else { return windowImage }
        let marginPx = Int(round(40.0 * scale))
        let outW = windowImage.width + marginPx * 2
        let outH = windowImage.height + marginPx * 2
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return windowImage
        }

        ctx.saveGState()
        let shadowColor = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: min(max(shadowIntensity, 0), 0.90))
        ctx.setShadow(
            offset: CGSize(width: 0, height: -12.0 * scale),
            blur: 26.0 * scale,
            color: shadowColor
        )
        ctx.draw(
            windowImage,
            in: CGRect(x: marginPx, y: marginPx, width: windowImage.width, height: windowImage.height)
        )
        ctx.restoreGState()
        return ctx.makeImage() ?? windowImage
    }
}

private extension CGRect {
    var area: CGFloat {
        guard !isNull && !isEmpty else { return 0 }
        return width * height
    }
}

/// macOS 13.0 Ventura single-frame `SCStream` grabber matching `SCScreenshotManager.captureImage(contentFilter:configuration:)`
/// (preserves alpha-transparent isolated windows, child popups, excluded self-windows, and Retina `sourceRect`).
private final class LegacySingleFrameStreamGrabber: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CGImage, Error>?
    private var streamRef: SCStream?

    static func capture(
        contentFilter: SCContentFilter,
        configuration: SCStreamConfiguration
    ) async throws -> CGImage {
        let grabber = LegacySingleFrameStreamGrabber()
        return try await grabber.run(contentFilter: contentFilter, configuration: configuration)
    }

    private func run(
        contentFilter: SCContentFilter,
        configuration: SCStreamConfiguration
    ) async throws -> CGImage {
        configuration.queueDepth = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        let stream = SCStream(filter: contentFilter, configuration: configuration, delegate: nil)
        self.streamRef = stream
        let queue = DispatchQueue(label: "com.lshot.capture.legacyFrame", qos: .userInitiated)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)

        let img: CGImage = try await withCheckedThrowingContinuation { cont in
            self.lock.lock()
            self.continuation = cont
            self.lock.unlock()

            Task {
                do {
                    try await stream.startCapture()
                } catch {
                    self.finish(with: .failure(error))
                }
            }
        }

        try? await stream.stopCapture()
        self.streamRef = nil
        return img
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = MetalShaderEngine.shared.ciContext.createCGImage(ciImage, from: ciImage.extent) else {
            return
        }
        finish(with: .success(cgImage))
    }

    private func finish(with result: Result<CGImage, Error>) {
        lock.lock()
        guard let cont = continuation else {
            lock.unlock()
            return
        }
        continuation = nil
        lock.unlock()
        cont.resume(with: result)
    }
}
