import Foundation
import CoreGraphics
import LShotCore
import LShotGraphics

/// Real-time bidirectional (Vertical & Horizontal) scrolling frame stitcher with automatic
/// Sticky Header / Footer / Sidebar detection and 1D luminance-gradient cross-correlation registration.
public final class ScrollingStitchEngine: @unchecked Sendable {
    public let axis: TiledStripBuffer.Axis
    public let buffer: TiledStripBuffer

    public private(set) var frameCount: Int = 0
    public private(set) var detectedStickyHeadPx: Int = 0
    public private(set) var detectedStickyTailPx: Int = 0
    public private(set) var isScrollingTooFastWarning: Bool = false
    public private(set) var consecutiveZeroMotionFrames: Int = 0

    private var previousFrame: CGImage?
    private var previousLumaProfile: [Double] = []
    private var latestTailSlice: CGImage?

    public init(axis: TiledStripBuffer.Axis = .vertical, tileMaxSpan: Int = 4096) {
        self.axis = axis
        self.buffer = TiledStripBuffer(axis: axis, tileMaxSpan: tileMaxSpan)
    }

    public var hasFilteredStickyMargins: Bool {
        detectedStickyHeadPx > 4 || detectedStickyTailPx > 4
    }

    /// Feeds the next captured viewport frame. Returns `deltaPixels` appended (`0` if stationary or reverse scroll).
    @discardableResult
    public func ingestFrame(_ frame: CGImage) -> Int {
        let primarySpan = (axis == .vertical) ? frame.height : frame.width
        guard primarySpan >= 32 else { return 0 }

        guard let prev = previousFrame else {
            // First frame: commit top/left + body tentatively (leaving potential bottom footer in latestTailSlice)
            previousFrame = frame
            previousLumaProfile = Self.computeGradientProfile(of: frame, axis: axis)
            buffer.appendStrip(frame)
            frameCount = 1
            return primarySpan
        }

        guard prev.width == frame.width && prev.height == frame.height else {
            return 0
        }

        // 1. Detect static Sticky Header & Sticky Footer margins (up to 28% of viewport at each end)
        let (headStatic, tailStatic) = Self.measureStaticMargins(prev: prev, curr: frame, axis: axis)
        let interiorCheck = Self.hasInteriorChanged(prev: prev, curr: frame, axis: axis, headMargin: headStatic, tailMargin: tailStatic)

        if !interiorCheck {
            consecutiveZeroMotionFrames += 1
            isScrollingTooFastWarning = false
            return 0
        }

        if frameCount == 1 && (headStatic > 4 || tailStatic > 4) {
            detectedStickyHeadPx = min(headStatic, primarySpan / 3)
            detectedStickyTailPx = min(tailStatic, primarySpan / 3)
            // Trim initial frame's sticky footer from buffer so footer doesn't appear in the middle of the document
            if detectedStickyTailPx > 0 {
                let keepSpan = primarySpan - detectedStickyTailPx
                let trimRect = (axis == .vertical)
                    ? CGRect(x: 0, y: 0, width: prev.width, height: keepSpan)
                    : CGRect(x: 0, y: 0, width: keepSpan, height: prev.height)
                if let trimmedFirst = prev.cropping(to: trimRect) {
                    let rebuilt = TiledStripBuffer(axis: axis, tileMaxSpan: buffer.tileMaxSpan)
                    rebuilt.appendStrip(trimmedFirst)
                    replaceBufferTiles(from: rebuilt)
                }
            }
        } else if headStatic > 4 || tailStatic > 4 {
            detectedStickyHeadPx = max(detectedStickyHeadPx, min(headStatic, primarySpan / 3))
            detectedStickyTailPx = max(detectedStickyTailPx, min(tailStatic, primarySpan / 3))
        }

        // 2. Estimate forward scroll displacement within dynamic interior [activeStart ..< activeEnd]
        let activeStart = detectedStickyHeadPx
        let activeEnd = max(activeStart + 24, primarySpan - detectedStickyTailPx)
        let activeSpan = activeEnd - activeStart

        let currProfile = Self.computeGradientProfile(of: frame, axis: axis)
        let (bestShift, correlation) = Self.estimateForwardDisplacement(
            prevProfile: previousLumaProfile,
            currProfile: currProfile,
            activeStart: activeStart,
            activeEnd: activeEnd
        )

        if bestShift <= 1 {
            consecutiveZeroMotionFrames += 1
            return 0
        }

        consecutiveZeroMotionFrames = 0
        let maxReliableShift = Int(Double(activeSpan) * 0.78)
        isScrollingTooFastWarning = (bestShift > maxReliableShift || correlation < 0.35)

        let clampedShift = min(bestShift, activeSpan)
        // Extract newly revealed strip at the bottom (vertical) or right (horizontal) of the active interior
        let stripStart = activeEnd - clampedShift
        let stripRect = (axis == .vertical)
            ? CGRect(x: 0, y: stripStart, width: frame.width, height: clampedShift)
            : CGRect(x: stripStart, y: 0, width: clampedShift, height: frame.height)

        if let newStrip = frame.cropping(to: stripRect) {
            buffer.appendStrip(newStrip)
        }

        // Save latest sticky footer/right margin to re-attach cleanly at finalize()
        if detectedStickyTailPx > 0 {
            let tailRect = (axis == .vertical)
                ? CGRect(x: 0, y: primarySpan - detectedStickyTailPx, width: frame.width, height: detectedStickyTailPx)
                : CGRect(x: primarySpan - detectedStickyTailPx, y: 0, width: detectedStickyTailPx, height: frame.height)
            latestTailSlice = frame.cropping(to: tailRect)
        }

        previousFrame = frame
        previousLumaProfile = currProfile
        frameCount += 1
        return clampedShift
    }

    /// Appends the final frame's sticky footer/tail once and returns the completed `TiledStripBuffer`.
    public func finalize() -> TiledStripBuffer {
        if let tail = latestTailSlice {
            buffer.appendStrip(tail)
            latestTailSlice = nil
        }
        return buffer
    }

    private func replaceBufferTiles(from other: TiledStripBuffer) {
        // Re-populate internal buffer cleanly
        if let img = other.assembleFullImage() {
            // Reset by creating fresh tile state
            bufferReset(with: img)
        }
    }

    private func bufferReset(with firstImage: CGImage) {
        // Direct rebuild via reflection-free helper: clear & append
        let fresh = TiledStripBuffer(axis: axis, tileMaxSpan: buffer.tileMaxSpan)
        fresh.appendStrip(firstImage)
        // Copy via pointer swap not needed if we add reset method, let's keep `buffer` reference stable:
        bufferReplaceAll(with: firstImage)
    }

    private func bufferReplaceAll(with image: CGImage) {
        // Implemented via extension in TiledStripBuffer or recreate: see helper below
        buffer.reset(with: image)
    }

    // MARK: - Signal Processing Helpers

    private static func extractDownsampledLumaGrid(_ image: CGImage, crossSamples: Int = 48) -> (grid: [UInt8], w: Int, h: Int) {
        let isWide = image.width > image.height
        let w = isWide ? image.width : min(crossSamples, image.width)
        let h = isWide ? min(crossSamples, image.height) : image.height
        // Keep exact primary axis resolution!
        let targetW = min(image.width, 96)
        let targetH = image.height
        _ = (w, h)
        var gray = [UInt8](repeating: 0, count: targetW * targetH)
        let cs = CGColorSpaceCreateDeviceGray()
        if let ctx = CGContext(
            data: &gray, width: targetW, height: targetH,
            bitsPerComponent: 8, bytesPerRow: targetW,
            space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) {
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        }
        return (gray, targetW, targetH)
    }

    private static func extractAxisGrid(_ image: CGImage, axis: TiledStripBuffer.Axis) -> (grid: [UInt8], primary: Int, cross: Int) {
        let primary = (axis == .vertical) ? image.height : image.width
        let cross = min(64, (axis == .vertical) ? image.width : image.height)
        let drawW = (axis == .vertical) ? cross : primary
        let drawH = (axis == .vertical) ? primary : cross
        var gray = [UInt8](repeating: 0, count: drawW * drawH)
        let cs = CGColorSpaceCreateDeviceGray()
        if let ctx = CGContext(
            data: &gray, width: drawW, height: drawH,
            bitsPerComponent: 8, bytesPerRow: drawW,
            space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) {
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: drawW, height: drawH))
        }

        if axis == .vertical {
            return (gray, primary, cross)
        } else {
            // Transpose so primary index [0..<primary] is contiguous row-major
            var transposed = [UInt8](repeating: 0, count: primary * cross)
            for p in 0..<primary {
                for c in 0..<cross {
                    transposed[p * cross + c] = gray[c * drawW + p]
                }
            }
            return (transposed, primary, cross)
        }
    }

    private static func measureStaticMargins(
        prev: CGImage,
        curr: CGImage,
        axis: TiledStripBuffer.Axis
    ) -> (head: Int, tail: Int) {
        let g1 = extractAxisGrid(prev, axis: axis)
        let g2 = extractAxisGrid(curr, axis: axis)
        let primary = g1.primary
        let cross = g1.cross
        let maxMargin = primary / 3

        func lineDiff(_ p: Int) -> Double {
            var sum = 0
            let base = p * cross
            for c in 0..<cross {
                sum += abs(Int(g1.grid[base + c]) - Int(g2.grid[base + c]))
            }
            return Double(sum) / Double(max(cross, 1))
        }

        var head = 0
        while head < maxMargin && lineDiff(head) < 3.0 {
            head += 1
        }

        var tail = 0
        while tail < maxMargin && lineDiff(primary - 1 - tail) < 3.0 {
            tail += 1
        }

        // Only treat as sticky margin if interior actually moved!
        var interiorDiffSum = 0.0
        var interiorCount = 0
        let midStart = max(head, primary / 3)
        let midEnd = min(primary - tail, (primary * 2) / 3)
        if midStart < midEnd {
            for p in stride(from: midStart, to: midEnd, by: 2) {
                interiorDiffSum += lineDiff(p)
                interiorCount += 1
            }
        }
        let avgInteriorDiff = interiorCount > 0 ? (interiorDiffSum / Double(interiorCount)) : 0
        if avgInteriorDiff < 4.5 {
            return (0, 0)
        }
        return (head, tail)
    }

    private static func hasInteriorChanged(
        prev: CGImage,
        curr: CGImage,
        axis: TiledStripBuffer.Axis,
        headMargin: Int,
        tailMargin: Int
    ) -> Bool {
        let g1 = extractAxisGrid(prev, axis: axis)
        let g2 = extractAxisGrid(curr, axis: axis)
        let start = min(headMargin + 4, g1.primary / 2)
        let end = max(start + 1, g1.primary - tailMargin - 4)
        var totalDiff = 0
        var samples = 0
        for p in stride(from: start, to: end, by: max(1, (end - start) / 48)) {
            let base = p * g1.cross
            for c in stride(from: 0, to: g1.cross, by: 2) {
                totalDiff += abs(Int(g1.grid[base + c]) - Int(g2.grid[base + c]))
                samples += 1
            }
        }
        guard samples > 0 else { return false }
        return (Double(totalDiff) / Double(samples)) >= 2.2
    }

    /// Computes a 1D edge-energy + mean-luminance signature along the scrolling axis for shift estimation.
    public static func computeGradientProfile(of image: CGImage, axis: TiledStripBuffer.Axis) -> [Double] {
        let g = extractAxisGrid(image, axis: axis)
        var profile = [Double](repeating: 0, count: g.primary)
        for p in 0..<g.primary {
            let base = p * g.cross
            var sum = 0
            var hGrad = 0
            for c in 0..<g.cross {
                let v = Int(g.grid[base + c])
                sum += v
                if c > 0 {
                    hGrad += abs(v - Int(g.grid[base + c - 1]))
                }
            }
            let mean = Double(sum) / Double(max(g.cross, 1))
            let edge = Double(hGrad) / Double(max(g.cross - 1, 1))
            profile[p] = mean * 0.45 + edge * 1.55
        }
        return profile
    }

    /// Finds `shift > 0` where `prevProfile[p + shift] ≈ currProfile[p]` inside `[activeStart ..< activeEnd]`.
    private static func estimateForwardDisplacement(
        prevProfile: [Double],
        currProfile: [Double],
        activeStart: Int,
        activeEnd: Int
    ) -> (shift: Int, correlation: Double) {
        let span = activeEnd - activeStart
        guard span >= 24, prevProfile.count == currProfile.count else { return (0, 0) }

        let maxSearchShift = Int(Double(span) * 0.85)
        guard maxSearchShift >= 2 else { return (0, 0) }

        var bestShift = 0
        var bestNCC = -1.0

        for shift in 2...maxSearchShift {
            let overlap = span - shift
            guard overlap >= 18 else { break }

            var meanA = 0.0
            var meanB = 0.0
            let step = overlap > 180 ? 2 : 1
            var count = 0
            for offset in stride(from: 0, to: overlap, by: step) {
                meanA += prevProfile[activeStart + shift + offset]
                meanB += currProfile[activeStart + offset]
                count += 1
            }
            guard count >= 8 else { continue }
            meanA /= Double(count)
            meanB /= Double(count)

            var num = 0.0
            var denA = 0.0
            var denB = 0.0
            for offset in stride(from: 0, to: overlap, by: step) {
                let da = prevProfile[activeStart + shift + offset] - meanA
                let db = currProfile[activeStart + offset] - meanB
                num += da * db
                denA += da * da
                denB += db * db
            }

            let denom = sqrt(denA * denB)
            let ncc: Double
            if denom < 1e-3 {
                // Uniform region fallback: use inverse MAE penalty
                var mae = 0.0
                for offset in stride(from: 0, to: overlap, by: step) {
                    mae += abs(prevProfile[activeStart + shift + offset] - currProfile[activeStart + offset])
                }
                mae /= Double(count)
                ncc = max(0, 1.0 - mae / 16.0) * 0.5
            } else {
                ncc = num / denom
            }

            if ncc > bestNCC {
                bestNCC = ncc
                bestShift = shift
            }
        }

        return (bestShift, bestNCC)
    }
}

public extension TiledStripBuffer {
    func reset(with singleImage: CGImage) {
        // Re-initializes tiles cleanly when trimming initial frame's sticky footer
        removeAllTiles()
        appendStrip(singleImage)
    }
}
