import Foundation
import CoreGraphics
import CoreMedia
import AVFoundation
import AppKit
import LShotCore
import LShotGraphics
import LShotAnnotate

public struct SmoothedCursorState: Equatable, Sendable {
    public var normalizedPosition: CGPoint
    public var velocityPerSecond: CGVector
    public var opacity: Double
    public var pressScale: Double
    public var activeRippleProgress: Double?
}

public struct CameraViewportState: Equatable, Sendable {
    public var normalizedCropRect: CGRect
    public var zoomScale: Double
    public var panVelocityUV: CGVector
}

/// Mathematical engine driving LShot Studio Mode:
/// non-linear segment & speed time-remapping, Catmull-Rom/damped cursor smoothing,
/// spring-eased Smart Zoom camera tracking (`Follow Cursor` & `Manual`), and dual-track audio waveform extraction.
public enum StudioMotionSolver {
    /// Maps output playback timestamp `outputTime` (`0 ... project.totalOutputDuration`)
    /// into the raw `screen_clean.mov` source timestamp, skipping cut segments and scaling speed ramps (`0.25x ~ 8x`).
    public static func mapOutputTimeToSourceTime(_ outputTime: Double, segments: [StudioTimelineSegment]) -> Double {
        let clampedOut = max(0, outputTime)
        var accumulatedOut = 0.0

        for seg in segments where !seg.isCut {
            let effDur = seg.effectiveDuration
            if clampedOut <= accumulatedOut + effDur {
                let localOut = clampedOut - accumulatedOut
                return min(seg.sourceEnd, seg.sourceStart + localOut * seg.speedMultiplier)
            }
            accumulatedOut += effDur
        }
        if let lastActive = segments.last(where: { !$0.isCut }) {
            return lastActive.sourceEnd
        }
        return segments.last?.sourceEnd ?? 0
    }

    /// Splits the segment containing `outputTime` into two segments so the user can cut out mistakes or apply a local Speed Ramp.
    public static func splitSegments(_ segments: [StudioTimelineSegment], atOutputTime outputTime: Double) -> [StudioTimelineSegment] {
        var result: [StudioTimelineSegment] = []
        var accum = 0.0
        var didSplit = false

        for seg in segments {
            if seg.isCut || didSplit {
                result.append(seg)
                continue
            }
            let dur = seg.effectiveDuration
            if outputTime > accum + 0.08 && outputTime < accum + dur - 0.08 {
                let localOut = outputTime - accum
                let splitSource = seg.sourceStart + localOut * seg.speedMultiplier
                let left = StudioTimelineSegment(sourceStart: seg.sourceStart, sourceEnd: splitSource, isCut: false, speedMultiplier: seg.speedMultiplier)
                let right = StudioTimelineSegment(sourceStart: splitSource, sourceEnd: seg.sourceEnd, isCut: false, speedMultiplier: seg.speedMultiplier)
                result.append(left)
                result.append(right)
                didSplit = true
            } else {
                result.append(seg)
            }
            accum += dur
        }
        return result
    }

    /// Evaluates smoothed ghost-free cursor position, velocity, idle auto-hide opacity, and click-ripple state at `sourceTime`.
    public static func evaluateCursor(
        at sourceTime: Double,
        samples: [TelemetrySample],
        smoothing: Double,
        autoHideIdle: Bool,
        showRipples: Bool
    ) -> SmoothedCursorState {
        let moveSamples = samples.filter {
            if case .move = $0.event { return true }
            if case .leftDown = $0.event { return true }
            if case .leftUp = $0.event { return true }
            return false
        }
        guard !moveSamples.isEmpty else {
            return SmoothedCursorState(normalizedPosition: CGPoint(x: 0.5, y: 0.5), velocityPerSecond: .zero, opacity: 1.0, pressScale: 1.0, activeRippleProgress: nil)
        }

        // Gaussian temporal kernel width governed by `smoothing` (0 -> raw 8ms, 1.0 -> 140ms silky trajectory)
        let windowHalfWidth = 0.008 + min(max(smoothing, 0), 1.0) * 0.135
        let posNow = sampleGaussianSmoothedPosition(at: sourceTime, from: moveSamples, sigma: windowHalfWidth * 0.5)
        let dt = 1.0 / 60.0
        let posPrev = sampleGaussianSmoothedPosition(at: max(0, sourceTime - dt), from: moveSamples, sigma: windowHalfWidth * 0.5)
        let vel = CGVector(dx: (posNow.x - posPrev.x) / dt, dy: (posNow.y - posPrev.y) / dt)

        // Idle cursor fade-out after 2.0 seconds of near-zero movement
        var opacity = 1.0
        if autoHideIdle {
            let pos1sAgo = sampleGaussianSmoothedPosition(at: max(0, sourceTime - 1.8), from: moveSamples, sigma: 0.04)
            let drift = hypot(posNow.x - pos1sAgo.x, posNow.y - pos1sAgo.y)
            if sourceTime > 2.2 && drift < 0.004 {
                opacity = 0.0
            }
        }

        // Click press-down & ripple animation (0.42s duration)
        var pressScale = 1.0
        var rippleProgress: Double? = nil
        if showRipples {
            let recentClicks = samples.filter {
                if case .leftDown = $0.event { return $0.timestamp <= sourceTime && (sourceTime - $0.timestamp) <= 0.45 }
                if case .rightDown = $0.event { return $0.timestamp <= sourceTime && (sourceTime - $0.timestamp) <= 0.45 }
                return false
            }
            if let latestClick = recentClicks.last {
                let age = sourceTime - latestClick.timestamp
                rippleProgress = min(max(age / 0.42, 0), 1.0)
                if age < 0.14 {
                    pressScale = 0.85 + 0.15 * (age / 0.14)
                }
            }
        }

        return SmoothedCursorState(
            normalizedPosition: posNow,
            velocityPerSecond: vel,
            opacity: opacity,
            pressScale: pressScale,
            activeRippleProgress: rippleProgress
        )
    }

    /// Evaluates Smart Zoom camera framing (`Follow Cursor` or `Manual`) with smooth S-curve spring transitions.
    public static func evaluateCamera(
        at sourceTime: Double,
        zoomBlocks: [StudioZoomBlock],
        samples: [TelemetrySample]
    ) -> CameraViewportState {
        let dt = 1.0 / 60.0
        let rectNow = rawCameraRect(at: sourceTime, zoomBlocks: zoomBlocks, samples: samples)
        let rectPrev = rawCameraRect(at: max(0, sourceTime - dt), zoomBlocks: zoomBlocks, samples: samples)
        let panVel = CGVector(
            dx: (rectNow.rect.midX - rectPrev.rect.midX),
            dy: (rectNow.rect.midY - rectPrev.rect.midY)
        )
        return CameraViewportState(
            normalizedCropRect: rectNow.rect,
            zoomScale: rectNow.scale,
            panVelocityUV: panVel
        )
    }

    public static func activeKeystrokeLabel(
        at sourceTime: Double,
        samples: [TelemetrySample],
        config: KeystrokeStudioConfig
    ) -> String? {
        guard config.isEnabled else { return nil }
        let hits = samples.filter { sample in
            if case .keystroke = sample.event {
                let msTag = Int(round(sample.timestamp * 1000))
                guard !config.suppressedTimestamps.contains(msTag) else { return false }
                return sample.timestamp <= sourceTime && (sourceTime - sample.timestamp) <= 1.35
            }
            return false
        }
        if let last = hits.last, case let .keystroke(label) = last.event {
            return label
        }
        return nil
    }

    /// Extracts normalized `[0 ... 1]` waveform amplitude bars from an audio track file (`audio_system.m4a` / `audio_mic.m4a`) via `AVAudioFile`.
    public static func extractAudioWaveform(from url: URL, bucketCount: Int = 140) -> [Float] {
        guard FileManager.default.fileExists(atPath: url.path), bucketCount > 0,
              let audioFile = try? AVAudioFile(forReading: url) else {
            return []
        }
        let totalFrames = AVAudioFrameCount(min(audioFile.length, 48_000 * 300))
        guard totalFrames > 0,
              let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: audioFile.fileFormat.sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: totalFrames) else {
            return []
        }
        try? audioFile.read(into: buffer, frameCount: totalFrames)
        let validCount = Int(buffer.frameLength)
        guard validCount > 0, let channelData = buffer.floatChannelData?[0] else { return [] }

        let step = max(1, validCount / bucketCount)
        var peaks: [Float] = []
        peaks.reserveCapacity(bucketCount)
        for b in 0..<bucketCount {
            let start = b * step
            let end = min(validCount, start + step)
            guard start < end else { peaks.append(0.05); continue }
            var maxAmp: Float = 0
            for i in stride(from: start, to: end, by: max(1, (end - start) / 64)) {
                let v = abs(channelData[i])
                if v > maxAmp { maxAmp = v }
            }
            peaks.append(min(1.0, max(0.04, maxAmp * 1.15)))
        }
        return peaks
    }

    // MARK: - Private Math Helpers

    private static func sampleGaussianSmoothedPosition(
        at time: Double,
        from samples: [TelemetrySample],
        sigma: Double
    ) -> CGPoint {
        guard sigma > 0.002 else {
            let nearest = samples.min(by: { abs($0.timestamp - time) < abs($1.timestamp - time) })!
            return CGPoint(x: min(max(nearest.normalizedX, 0), 1), y: min(max(nearest.normalizedY, 0), 1))
        }

        let radius = sigma * 3.0
        var sumW = 0.0
        var sumX = 0.0
        var sumY = 0.0
        let inv2Sigma2 = 1.0 / (2.0 * sigma * sigma)

        for s in samples where abs(s.timestamp - time) <= radius {
            let dt = s.timestamp - time
            let w = exp(-(dt * dt) * inv2Sigma2)
            sumW += w
            sumX += s.normalizedX * w
            sumY += s.normalizedY * w
        }

        if sumW < 1e-5 {
            let nearest = samples.min(by: { abs($0.timestamp - time) < abs($1.timestamp - time) })!
            return CGPoint(x: min(max(nearest.normalizedX, 0), 1), y: min(max(nearest.normalizedY, 0), 1))
        }
        return CGPoint(
            x: min(max(sumX / sumW, 0), 1),
            y: min(max(sumY / sumW, 0), 1)
        )
    }

    private static func rawCameraRect(
        at time: Double,
        zoomBlocks: [StudioZoomBlock],
        samples: [TelemetrySample]
    ) -> (rect: CGRect, scale: Double) {
        // Find active or transitioning zoom block
        guard let block = zoomBlocks.first(where: {
            time >= ($0.startTime - $0.transitionDuration) && time <= ($0.endTime + $0.transitionDuration)
        }) else {
            return (CGRect(x: 0, y: 0, width: 1, height: 1), 1.0)
        }

        let tr = max(block.transitionDuration, 0.08)
        let weightIn = smoothStep((time - (block.startTime - tr)) / tr)
        let weightOut = 1.0 - smoothStep((time - block.endTime) / tr)
        let blend = min(max(min(weightIn, weightOut), 0.0), 1.0)

        let activeScale = 1.0 + (block.scale - 1.0) * blend
        guard activeScale > 1.001 else {
            return (CGRect(x: 0, y: 0, width: 1, height: 1), 1.0)
        }

        let targetCenter: CGPoint
        switch block.mode {
        case .manual(let manualCenter):
            targetCenter = manualCenter
        case .followCursor:
            // Heavily damped dead-zone cursor tracking so camera glides cinematically without jitter
            let cursor = sampleGaussianSmoothedPosition(at: time, from: samples.isEmpty ? [TelemetrySample(timestamp: 0, normalizedX: 0.5, normalizedY: 0.5)] : samples, sigma: 0.22)
            targetCenter = cursor
        }

        let viewW = 1.0 / activeScale
        let viewH = 1.0 / activeScale
        let clampedX = min(max(targetCenter.x - viewW * 0.5, 0.0), 1.0 - viewW)
        let clampedY = min(max(targetCenter.y - viewH * 0.5, 0.0), 1.0 - viewH)
        return (CGRect(x: clampedX, y: clampedY, width: viewW, height: viewH), activeScale)
    }

    private static func smoothStep(_ x: Double) -> Double {
        let t = min(max(x, 0.0), 1.0)
        // Quintic Perlin smootherstep for zero-jerk spring feel
        return t * t * t * (t * (t * 6.0 - 15.0) + 10.0)
    }
}

// MARK: - Studio Mode Frame Compositor & Offline Hardware Exporter

public enum StudioFrameCompositor {
    public static func compositeFrame(
        cleanScreenFrame: CGImage,
        webcamFrame: CGImage?,
        cursorSprite: CGImage?,
        sourceTime: Double,
        project: StudioProject,
        telemetry: [TelemetrySample],
        backingScale: Double = 2.0
    ) -> CGImage {
        let srcW = Double(cleanScreenFrame.width)
        let srcH = Double(cleanScreenFrame.height)

        // 1. Evaluate Smart Zoom camera & smoothed cursor
        let cam = StudioMotionSolver.evaluateCamera(at: sourceTime, zoomBlocks: project.zoomBlocks, samples: telemetry)
        let cursor = StudioMotionSolver.evaluateCursor(
            at: sourceTime,
            samples: telemetry,
            smoothing: project.cursorSmoothing,
            autoHideIdle: project.autoHideIdleCursor,
            showRipples: project.showClickRipples
        )

        // 2. Draw zoomed screen + ghost-free vector/snapshot cursor + click ripple onto working canvas
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: cleanScreenFrame.width, height: cleanScreenFrame.height,
            bitsPerComponent: 8, bytesPerRow: 0, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return cleanScreenFrame
        }
        ctx.interpolationQuality = .high

        let cropPx = CGRect(
            x: cam.normalizedCropRect.minX * srcW,
            y: cam.normalizedCropRect.minY * srcH,
            width: max(4, cam.normalizedCropRect.width * srcW),
            height: max(4, cam.normalizedCropRect.height * srcH)
        )
        if let zoomedSub = cleanScreenFrame.cropping(to: cropPx) {
            ctx.draw(zoomedSub, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
        } else {
            ctx.draw(cleanScreenFrame, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
        }

        // Transform cursor normalized coordinates into zoomed viewport coordinates
        if cursor.opacity > 0.01 && cam.normalizedCropRect.insetBy(dx: -0.05, dy: -0.05).contains(cursor.normalizedPosition) {
            let localNormX = (cursor.normalizedPosition.x - cam.normalizedCropRect.minX) / cam.normalizedCropRect.width
            let localNormTopY = (cursor.normalizedPosition.y - cam.normalizedCropRect.minY) / cam.normalizedCropRect.height
            let tipX = localNormX * srcW
            let tipBottomY = (1.0 - localNormTopY) * srcH

            // Click ripple animation
            if let prog = cursor.activeRippleProgress {
                let maxR = 38.0 * backingScale * project.cursorScale
                let r = 8.0 + maxR * prog
                let alpha = (1.0 - prog) * 0.72
                ctx.saveGState()
                ctx.setStrokeColor(CGColor(
                    srgbRed: project.clickRippleColor.r,
                    green: project.clickRippleColor.g,
                    blue: project.clickRippleColor.b,
                    alpha: alpha
                ))
                ctx.setLineWidth(3.0 * backingScale)
                ctx.strokeEllipse(in: CGRect(x: tipX - r, y: tipBottomY - r, width: r * 2, height: r * 2))
                ctx.restoreGState()
            }

            // High-DPI ghost-free cursor sprite
            let cursorDim = 28.0 * backingScale * project.cursorScale * cursor.pressScale * sqrt(cam.zoomScale)
            ctx.saveGState()
            ctx.setAlpha(cursor.opacity)
            if let sprite = cursorSprite {
                // Sprite tip is near top-left of sprite
                let drawRect = CGRect(x: tipX - cursorDim * 0.10, y: tipBottomY - cursorDim * 0.92, width: cursorDim, height: cursorDim)
                ctx.draw(sprite, in: drawRect)
            } else {
                ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.05, blue: 0.07, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: tipX - 8, y: tipBottomY - 8, width: 16, height: 16))
            }
            ctx.restoreGState()
        }

        var workingFrame = ctx.makeImage() ?? cleanScreenFrame

        // 3. Apply Runtime Metal Cinematic Directional Motion Blur
        let blurStrength = project.motionBlur.strengthFactor
        if blurStrength > 0.01 {
            let combinedVel = CGVector(
                dx: (-cam.panVelocityUV.dx * 1.4 + cursor.velocityPerSecond.dx * 0.004) * blurStrength,
                dy: (cam.panVelocityUV.dy * 1.4 - cursor.velocityPerSecond.dy * 0.004) * blurStrength
            )
            workingFrame = MetalShaderEngine.shared.applyDirectionalMotionBlur(to: workingFrame, velocityUV: combinedVel)
        }

        // 4. Apply Background Tool canvas, padding, rounded corners, shadow & output aspect ratio
        var framedStyle = project.backgroundStyle
        framedStyle.aspectRatio = project.outputAspectRatio
        if framedStyle.hasStyledFraming || project.outputAspectRatio != .auto {
            if case .none = framedStyle.fillStyle, project.outputAspectRatio != .auto {
                framedStyle.fillStyle = .gradient(.studioSlate)
            }
            workingFrame = AnnotationRenderer.applyBackgroundFraming(to: workingFrame, style: framedStyle, scale: backingScale)
        }

        // 5. Overlay post-recording Webcam PIP & Keystroke Capsule
        let hasWebcam = project.webcam.isEnabled && webcamFrame != nil
        let keystrokeText = StudioMotionSolver.activeKeystrokeLabel(at: sourceTime, samples: telemetry, config: project.keystrokes)
        if hasWebcam || keystrokeText != nil {
            workingFrame = drawOverlays(
                onto: workingFrame,
                webcamFrame: webcamFrame,
                webcamConfig: project.webcam,
                isZoomedIn: cam.zoomScale > 1.25,
                keystrokeLabel: keystrokeText,
                keystrokeConfig: project.keystrokes,
                scale: backingScale
            )
        }

        return workingFrame
    }

    private static func drawOverlays(
        onto base: CGImage,
        webcamFrame: CGImage?,
        webcamConfig: WebcamStudioConfig,
        isZoomedIn: Bool,
        keystrokeLabel: String?,
        keystrokeConfig: KeystrokeStudioConfig,
        scale: Double
    ) -> CGImage {
        let w = CGFloat(base.width)
        let h = CGFloat(base.height)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: base.width, height: base.height,
            bitsPerComponent: 8, bytesPerRow: 0, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return base }

        ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Webcam PIP
        if webcamConfig.isEnabled, let camImg = webcamFrame {
            let duckFactor: CGFloat = (webcamConfig.autoDuckDuringZoom && isZoomedIn) ? 0.68 : 1.0
            let pipSize = min(w, h) * CGFloat(webcamConfig.relativeWidth) * duckFactor
            let cx = min(max(CGFloat(webcamConfig.normalizedPosition.x) * w, pipSize * 0.55), w - pipSize * 0.55)
            let cy = min(max(CGFloat(webcamConfig.normalizedPosition.y) * h, pipSize * 0.55), h - pipSize * 0.55)
            let pipRect = CGRect(x: cx - pipSize * 0.5, y: cy - pipSize * 0.5, width: pipSize, height: pipSize)

            let clipPath: CGPath = (webcamConfig.shape == .circle)
                ? CGPath(ellipseIn: pipRect, transform: nil)
                : CGPath(roundedRect: pipRect, cornerWidth: pipSize * 0.24, cornerHeight: pipSize * 0.24, transform: nil)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -6 * scale), blur: 18 * scale, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
            ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1))
            ctx.addPath(clipPath)
            ctx.fillPath()
            ctx.restoreGState()

            ctx.saveGState()
            ctx.addPath(clipPath)
            ctx.clip()
            ctx.draw(camImg, in: pipRect)
            ctx.restoreGState()

            ctx.saveGState()
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.85))
            ctx.setLineWidth(2.0 * scale)
            ctx.addPath(clipPath)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Keystroke Pill
        if let label = keystrokeLabel {
            let font = NSFont.monospacedDigitSystemFont(ofSize: CGFloat(keystrokeConfig.fontSize * scale), weight: .bold)
            let fg: NSColor = keystrokeConfig.darkTheme ? .white : .black
            let attr = NSAttributedString(string: label, attributes: [.font: font, .foregroundColor: fg])
            let sz = attr.size()
            let pillW = sz.width + 32 * scale
            let pillH = sz.height + 16 * scale
            let pillRect = CGRect(
                x: (w - pillW) * 0.5,
                y: max(20, CGFloat(keystrokeConfig.bottomNormalizedY) * h),
                width: pillW,
                height: pillH
            )
            ctx.saveGState()
            let bgCol = keystrokeConfig.darkTheme
                ? CGColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.86)
                : CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 0.90)
            ctx.setFillColor(bgCol)
            ctx.addPath(CGPath(roundedRect: pillRect, cornerWidth: 12 * scale, cornerHeight: 12 * scale, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            attr.draw(at: CGPoint(x: pillRect.minX + 16 * scale, y: pillRect.minY + 8 * scale))
            NSGraphicsContext.restoreGraphicsState()
        }

        return ctx.makeImage() ?? base
    }
}

public enum StudioOfflineExporter {
    /// Renders the edited `StudioProject` offline at hardware speed into MP4 (with mixed System + Mic audio) or High-Res GIF.
    public static func export(
        record: HistoryRecord,
        project: StudioProject,
        to destinationURL: URL,
        asGIF: Bool,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws {
        let screenAsset = AVURLAsset(url: record.cleanScreenVideoURL)
        let screenGen = AVAssetImageGenerator(asset: screenAsset)
        screenGen.appliesPreferredTrackTransform = true
        screenGen.requestedTimeToleranceBefore = .zero
        screenGen.requestedTimeToleranceAfter = .zero

        var webcamGen: AVAssetImageGenerator? = nil
        if project.webcam.isEnabled && FileManager.default.fileExists(atPath: record.webcamVideoURL.path) {
            let wg = AVAssetImageGenerator(asset: AVURLAsset(url: record.webcamVideoURL))
            wg.appliesPreferredTrackTransform = true
            wg.requestedTimeToleranceBefore = CMTime(seconds: 0.04, preferredTimescale: 600)
            wg.requestedTimeToleranceAfter = CMTime(seconds: 0.04, preferredTimescale: 600)
            webcamGen = wg
        }

        let telemetry = BundleStore.shared.loadTelemetry(in: record.bundleURL)
        let cursorSprite = BundleStore.shared.loadCGImage(at: record.cursorsDirectoryURL.appendingPathComponent("arrow.png"))
        let totalOutDur = max(0.2, project.totalOutputDuration)

        if asGIF {
            let fps = 15.0
            let step = 1.0 / fps
            let totalFrames = max(1, Int(ceil(totalOutDur * fps)))
            var gifFrames: [LShotGIFEncoder.Frame] = []
            gifFrames.reserveCapacity(totalFrames)

            for i in 0..<totalFrames {
                let tOut = Double(i) * step
                let tSrc = StudioMotionSolver.mapOutputTimeToSourceTime(tOut, segments: project.segments)
                let cm = CMTime(seconds: tSrc, preferredTimescale: 600)
                if let (rawCG, _) = try? await screenGen.image(at: cm) {
                    let camCG = try? await webcamGen?.image(at: cm).image
                    let comp = StudioFrameCompositor.compositeFrame(
                        cleanScreenFrame: rawCG,
                        webcamFrame: camCG,
                        cursorSprite: cursorSprite,
                        sourceTime: tSrc,
                        project: project,
                        telemetry: telemetry,
                        backingScale: record.manifest.backingScaleFactor
                    )
                    gifFrames.append(.init(image: comp, delaySeconds: step))
                }
                onProgress(Double(i + 1) / Double(totalFrames) * 0.85)
            }

            let gifData = try LShotGIFEncoder.encode(frames: gifFrames, loopCount: 0, maxDimension: 1080, enableDithering: true)
            try gifData.write(to: destinationURL, options: .atomic)
            try? gifData.write(to: record.quickExportGIFURL, options: .atomic)
            onProgress(1.0)
            return
        }

        // MP4 Video Export via VideoToolbox HEVC/H.264 + Dual Audio Mixing
        let fps = max(24, min(project.frameRate, 60))
        let step = 1.0 / Double(fps)
        let totalFrames = max(1, Int(ceil(totalOutDur * Double(fps))))

        // Probe first frame dimensions
        let firstSrc = StudioMotionSolver.mapOutputTimeToSourceTime(0, segments: project.segments)
        let (seedCG, _) = try await screenGen.image(at: CMTime(seconds: firstSrc, preferredTimescale: 600))
        let seedComp = StudioFrameCompositor.compositeFrame(
            cleanScreenFrame: seedCG,
            webcamFrame: nil,
            cursorSprite: cursorSprite,
            sourceTime: firstSrc,
            project: project,
            telemetry: telemetry,
            backingScale: record.manifest.backingScaleFactor
        )
        let outW = seedComp.width & ~1
        let outH = seedComp.height & ~1

        let tempVideoOnlyURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lshot_studio_vid_\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: tempVideoOnlyURL) }

        // Try hardware H.264 MP4 first; automatically fall back to in-process Motion-JPEG MOV if hardware VideoToolbox XPC is unavailable (e.g. headless CI/VM/sandbox)
        var activeCodec: AVVideoCodecType = .h264
        var activeFileType: AVFileType = .mp4

        func runVideoEncodePass(codec: AVVideoCodecType, fileType: AVFileType, outURL: URL) async throws -> Bool {
            try? FileManager.default.removeItem(at: outURL)
            let writer = try AVAssetWriter(outputURL: outURL, fileType: fileType)
            var vidSettings: [String: Any] = [
                AVVideoCodecKey: codec,
                AVVideoWidthKey: outW,
                AVVideoHeightKey: outH
            ]
            if codec == .h264 {
                vidSettings[AVVideoCompressionPropertiesKey] = [
                    AVVideoAverageBitRateKey: max(8_000_000, outW * outH * 5)
                ]
            }
            let vidInput = AVAssetWriterInput(mediaType: .video, outputSettings: vidSettings)
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: vidInput,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                    kCVPixelBufferWidthKey as String: outW,
                    kCVPixelBufferHeightKey as String: outH
                ]
            )
            guard writer.canAdd(vidInput) else { return false }
            writer.add(vidInput)
            guard writer.startWriting() else { return false }
            writer.startSession(atSourceTime: .zero)

            for i in 0..<totalFrames {
                if writer.status == .failed { return false }
                while !vidInput.isReadyForMoreMediaData && writer.status == .writing {
                    try await Task.sleep(nanoseconds: 4_000_000)
                }
                let tOut = Double(i) * step
                let tSrc = StudioMotionSolver.mapOutputTimeToSourceTime(tOut, segments: project.segments)
                let cmSrc = CMTime(seconds: tSrc, preferredTimescale: 600)
                if let (rawCG, _) = try? await screenGen.image(at: cmSrc) {
                    let camCG = try? await webcamGen?.image(at: cmSrc).image
                    let comp = StudioFrameCompositor.compositeFrame(
                        cleanScreenFrame: rawCG,
                        webcamFrame: camCG,
                        cursorSprite: cursorSprite,
                        sourceTime: tSrc,
                        project: project,
                        telemetry: telemetry,
                        backingScale: record.manifest.backingScaleFactor
                    )
                    if let pb = makePixelBuffer(from: comp, width: outW, height: outH, pool: adaptor.pixelBufferPool) {
                        let pts = CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps))
                        if !adaptor.append(pb, withPresentationTime: pts) {
                            return false
                        }
                    }
                }
                onProgress(Double(i + 1) / Double(totalFrames) * 0.88)
            }

            vidInput.markAsFinished()
            await writer.finishWriting()
            return writer.status == .completed
        }

        let hwOK = (try? await runVideoEncodePass(codec: activeCodec, fileType: activeFileType, outURL: tempVideoOnlyURL)) ?? false
        if !hwOK {
            activeCodec = .jpeg
            activeFileType = .mov
            let swOK = try await runVideoEncodePass(codec: activeCodec, fileType: activeFileType, outURL: tempVideoOnlyURL)
            if !swOK {
                throw BundleStoreError.imageEncodingFailed
            }
        }

        // Mux dual audio tracks (System Audio + Mic Audio) across non-cut segments with independent gain
        try await muxEditedAudioTracks(
            renderedVideoURL: tempVideoOnlyURL,
            record: record,
            project: project,
            destinationURL: destinationURL
        )
        try? FileManager.default.removeItem(at: record.quickExportVideoURL)
        try? FileManager.default.copyItem(at: destinationURL, to: record.quickExportVideoURL)
        onProgress(1.0)
    }

    private static func muxEditedAudioTracks(
        renderedVideoURL: URL,
        record: HistoryRecord,
        project: StudioProject,
        destinationURL: URL
    ) async throws {
        let hasSys = FileManager.default.fileExists(atPath: record.systemAudioURL.path) && project.systemAudioGain > 0.01
        let hasMic = FileManager.default.fileExists(atPath: record.micAudioURL.path) && project.micAudioGain > 0.01

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }

        guard hasSys || hasMic else {
            try FileManager.default.copyItem(at: renderedVideoURL, to: destinationURL)
            return
        }

        let comp = AVMutableComposition()
        let videoAsset = AVURLAsset(url: renderedVideoURL)
        if let vTrack = try? await videoAsset.loadTracks(withMediaType: .video).first,
           let compV = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let vDur = (try? await videoAsset.load(.duration)) ?? .zero
            try? compV.insertTimeRange(CMTimeRange(start: .zero, duration: vDur), of: vTrack, at: .zero)
        }

        var mixParams: [AVMutableAudioMixInputParameters] = []

        func appendAudioAsset(url: URL, gain: Double) async {
            let asset = AVURLAsset(url: url)
            guard let srcTrack = try? await asset.loadTracks(withMediaType: .audio).first,
                  let dstTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                return
            }
            let assetDur = (try? await asset.load(.duration)) ?? .zero
            var insertCursor: CMTime = .zero
            for seg in project.segments where !seg.isCut {
                let start = CMTime(seconds: seg.sourceStart, preferredTimescale: 600)
                let rawLen = CMTime(seconds: seg.sourceEnd - seg.sourceStart, preferredTimescale: 600)
                let clampedLen = CMTimeMinimum(rawLen, CMTimeSubtract(assetDur, start))
                guard clampedLen.seconds > 0.01 else { continue }
                try? dstTrack.insertTimeRange(CMTimeRange(start: start, duration: clampedLen), of: srcTrack, at: insertCursor)
                let scaledLen = CMTime(seconds: seg.effectiveDuration, preferredTimescale: 600)
                dstTrack.scaleTimeRange(CMTimeRange(start: insertCursor, duration: clampedLen), toDuration: scaledLen)
                insertCursor = CMTimeAdd(insertCursor, scaledLen)
            }
            let p = AVMutableAudioMixInputParameters(track: dstTrack)
            p.setVolume(Float(min(max(gain, 0), 2.0)), at: .zero)
            mixParams.append(p)
        }

        if hasSys { await appendAudioAsset(url: record.systemAudioURL, gain: project.systemAudioGain) }
        if hasMic { await appendAudioAsset(url: record.micAudioURL, gain: project.micAudioGain) }

        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = mixParams

        guard let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else {
            try FileManager.default.copyItem(at: renderedVideoURL, to: destinationURL)
            return
        }
        session.audioMix = audioMix
        if #available(macOS 15.0, *) {
            try await session.export(to: destinationURL, as: .mp4)
        } else {
            session.outputURL = destinationURL
            session.outputFileType = .mp4
            await session.export()
            if let err = session.error {
                throw err
            }
        }
    }

    private static func makePixelBuffer(from image: CGImage, width: Int, height: Int, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
        } else {
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
        }
        guard let pixelBuffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: base, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixelBuffer
    }
}
