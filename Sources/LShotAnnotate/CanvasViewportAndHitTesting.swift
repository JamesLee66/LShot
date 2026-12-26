import Foundation
import CoreGraphics
import LShotCore

/// Viewport zoom mode for the Annotate interactive canvas.
public enum CanvasZoomMode: Equatable, Sendable {
    case fitWindow
    case fitWidth
    case actual(Double)
}

/// Axis for custom canvas overlay scrollbars.
public enum CanvasScrollAxis: Equatable, Sendable {
    case horizontal
    case vertical
}

/// Position and length of a scrollbar thumb along its track (leading-edge origin in points).
public struct CanvasScrollThumb: Equatable, Sendable {
    public var start: CGFloat
    public var length: CGFloat

    public init(start: CGFloat, length: CGFloat) {
        self.start = start
        self.length = length
    }
}

/// Pure, testable zoom and scroll viewport state for the Annotate canvas.
/// All viewport coordinates use top-left origin in screen points; image coordinates use top-left pixels.
public struct CanvasViewport: Equatable, Sendable {
    public static let presets: [Double] = [0.10, 0.25, 0.50, 0.75, 1.0, 1.5, 2.0, 3.0, 4.0, 8.0]
    public static let minZoom: Double = 0.10
    public static let maxZoom: Double = 8.0

    public var mode: CanvasZoomMode
    /// Scroll offset from the top-left of the displayed image in screen points (always >= 0 after clamping).
    public var contentOffset: CGPoint

    public init(mode: CanvasZoomMode = .fitWindow, contentOffset: CGPoint = .zero) {
        self.mode = mode
        self.contentOffset = contentOffset
    }

    /// Screen points per base/composite image pixel under the current zoom mode.
    public func pointsPerPixel(
        imagePixelSize: CGSize,
        backingScale: Double,
        viewportSize: CGSize
    ) -> CGFloat {
        guard imagePixelSize.width > 0,
              imagePixelSize.height > 0,
              viewportSize.width > 0,
              viewportSize.height > 0 else {
            return 1.0
        }
        let safeScale = max(backingScale, 1.0)
        switch mode {
        case .fitWindow:
            let sx = viewportSize.width / imagePixelSize.width
            let sy = viewportSize.height / imagePixelSize.height
            return min(sx, sy)
        case .fitWidth:
            return viewportSize.width / imagePixelSize.width
        case .actual(let zoom):
            let clamped = min(max(zoom, Self.minZoom), Self.maxZoom)
            return CGFloat(clamped / safeScale)
        }
    }

    /// Effective zoom ratio where 1.0 (100%) means 1 image point (`pixel / backingScale`) = 1 screen point.
    public func effectiveZoom(
        imagePixelSize: CGSize,
        backingScale: Double,
        viewportSize: CGSize
    ) -> Double {
        let ppp = pointsPerPixel(
            imagePixelSize: imagePixelSize,
            backingScale: backingScale,
            viewportSize: viewportSize
        )
        return Double(ppp) * max(backingScale, 1.0)
    }

    /// Rounded percentage label value (e.g. `100` for 100%).
    public func zoomPercent(
        imagePixelSize: CGSize,
        backingScale: Double,
        viewportSize: CGSize
    ) -> Int {
        let z = effectiveZoom(
            imagePixelSize: imagePixelSize,
            backingScale: backingScale,
            viewportSize: viewportSize
        )
        return Int((z * 100.0).rounded())
    }

    /// Displayed image rect in top-left viewport coordinates (screen points).
    /// Centers along any axis that fits within the viewport; applies `-contentOffset` when larger.
    public func imageRect(
        imagePixelSize: CGSize,
        backingScale: Double,
        viewportSize: CGSize
    ) -> CGRect {
        let ppp = pointsPerPixel(
            imagePixelSize: imagePixelSize,
            backingScale: backingScale,
            viewportSize: viewportSize
        )
        let dispW = imagePixelSize.width * ppp
        let dispH = imagePixelSize.height * ppp

        let originX: CGFloat
        if dispW <= viewportSize.width {
            originX = (viewportSize.width - dispW) * 0.5
        } else {
            let maxX = dispW - viewportSize.width
            let clampedX = min(max(contentOffset.x, 0), maxX)
            originX = -clampedX
        }

        let originY: CGFloat
        if dispH <= viewportSize.height {
            originY = (viewportSize.height - dispH) * 0.5
        } else {
            let maxY = dispH - viewportSize.height
            let clampedY = min(max(contentOffset.y, 0), maxY)
            originY = -clampedY
        }

        return CGRect(x: originX, y: originY, width: dispW, height: dispH)
    }

    /// Clamps `contentOffset` to valid scroll bounds `[0, max(0, displayed - viewport)]` on each axis.
    public mutating func clampOffset(
        imagePixelSize: CGSize,
        backingScale: Double,
        viewportSize: CGSize
    ) {
        let ppp = pointsPerPixel(
            imagePixelSize: imagePixelSize,
            backingScale: backingScale,
            viewportSize: viewportSize
        )
        let dispW = imagePixelSize.width * ppp
        let dispH = imagePixelSize.height * ppp
        let maxX = max(0, dispW - viewportSize.width)
        let maxY = max(0, dispH - viewportSize.height)
        contentOffset.x = min(max(contentOffset.x, 0), maxX)
        contentOffset.y = min(max(contentOffset.y, 0), maxY)
    }

    /// Zooms to `newZoom` while keeping the image point under `anchor` (top-left viewport points) stationary.
    public mutating func setZoom(
        _ newZoom: Double,
        anchor: CGPoint,
        imagePixelSize: CGSize,
        backingScale: Double,
        viewportSize: CGSize
    ) {
        let clampedZoom = min(max(newZoom, Self.minZoom), Self.maxZoom)
        let oldPPP = pointsPerPixel(
            imagePixelSize: imagePixelSize,
            backingScale: backingScale,
            viewportSize: viewportSize
        )
        let oldRect = imageRect(
            imagePixelSize: imagePixelSize,
            backingScale: backingScale,
            viewportSize: viewportSize
        )
        guard oldPPP > 0 else {
            mode = .actual(clampedZoom)
            contentOffset = .zero
            return
        }

        let imgX = (anchor.x - oldRect.origin.x) / oldPPP
        let imgY = (anchor.y - oldRect.origin.y) / oldPPP

        mode = .actual(clampedZoom)

        let newPPP = pointsPerPixel(
            imagePixelSize: imagePixelSize,
            backingScale: backingScale,
            viewportSize: viewportSize
        )
        let newOriginX = anchor.x - imgX * newPPP
        let newOriginY = anchor.y - imgY * newPPP
        contentOffset = CGPoint(x: -newOriginX, y: -newOriginY)
        clampOffset(
            imagePixelSize: imagePixelSize,
            backingScale: backingScale,
            viewportSize: viewportSize
        )
    }

    /// Adjusts scroll offset by `delta` (in top-left screen points) and clamps to image bounds.
    public mutating func pan(
        by delta: CGSize,
        imagePixelSize: CGSize,
        backingScale: Double,
        viewportSize: CGSize
    ) {
        contentOffset.x += delta.width
        contentOffset.y += delta.height
        clampOffset(
            imagePixelSize: imagePixelSize,
            backingScale: backingScale,
            viewportSize: viewportSize
        )
    }

    /// Next zoom preset strictly greater than `z` (within epsilon `0.001`), clamping to `maxZoom`.
    public static func nextPreset(after z: Double) -> Double {
        presets.first(where: { $0 > z + 0.001 }) ?? maxZoom
    }

    /// Previous zoom preset strictly less than `z` (within epsilon `0.001`), clamping to `minZoom`.
    public static func previousPreset(before z: Double) -> Double {
        presets.last(where: { $0 < z - 0.001 }) ?? minZoom
    }

    /// Displayed image dimensions in screen points under the current zoom mode.
    public func displayedSize(
        imagePixelSize: CGSize,
        backingScale: Double,
        viewportSize: CGSize
    ) -> CGSize {
        let ppp = pointsPerPixel(
            imagePixelSize: imagePixelSize,
            backingScale: backingScale,
            viewportSize: viewportSize
        )
        return CGSize(width: imagePixelSize.width * ppp, height: imagePixelSize.height * ppp)
    }

    /// Computes scrollbar thumb leading offset & length along `trackLength`, or `nil` if content fits.
    public static func scrollThumb(
        trackLength: CGFloat,
        contentLength: CGFloat,
        viewportLength: CGFloat,
        offset: CGFloat,
        minThumbLength: CGFloat = 28
    ) -> CanvasScrollThumb? {
        guard contentLength > viewportLength + 0.5, trackLength > 1 else { return nil }
        let rawLen = trackLength * viewportLength / contentLength
        let len = min(trackLength, max(minThumbLength, rawLen))
        let maxOffset = contentLength - viewportLength
        let travel = max(0, trackLength - len)
        let ratio = min(max(offset / maxOffset, 0), 1)
        let start = travel * ratio
        return CanvasScrollThumb(start: start, length: len)
    }

    /// Maps a scrollbar thumb leading position along `trackLength` back to a content scroll offset.
    public static func scrollOffset(
        forThumbStart start: CGFloat,
        trackLength: CGFloat,
        thumbLength: CGFloat,
        contentLength: CGFloat,
        viewportLength: CGFloat
    ) -> CGFloat {
        let maxOffset = max(0, contentLength - viewportLength)
        let travel = trackLength - thumbLength
        if travel <= 0.0001 { return 0 }
        let ratio = min(max(start / travel, 0), 1)
        return ratio * maxOffset
    }
}

/// Geometry-aware hit-tester for vector annotations in base-image pixel coordinates.
/// Outline shapes, lines, arrows, and freehand strokes hit on their stroke only so users can
/// draw inside hollow rectangles/ellipses; filled shapes, redactions, spotlights, text, counters,
/// stickers, and loupes hit across their full interior.
public enum AnnotationHitTester {
    public static func hitTest(
        items: [AnnotationItem],
        at point: CGPoint,
        basePixelTolerance: CGFloat,
        extraPixelPadding: CGFloat
    ) -> UUID? {
        for item in items.reversed() {
            if isHit(
                item,
                at: point,
                basePixelTolerance: basePixelTolerance,
                extraPixelPadding: extraPixelPadding
            ) {
                return item.id
            }
        }
        return nil
    }

    public static func isHit(
        _ item: AnnotationItem,
        at point: CGPoint,
        basePixelTolerance: CGFloat,
        extraPixelPadding: CGFloat
    ) -> Bool {
        func strokeTol(_ lineWidth: Double) -> CGFloat {
            let halfLW = CGFloat(lineWidth) * 0.5 + extraPixelPadding
            return max(basePixelTolerance, halfLW)
        }

        switch item.payload {
        case let .shape(kind, start, end, _, _, lineWidth):
            let tol = strokeTol(lineWidth)
            switch kind {
            case .line:
                return distance(point, toSegment: start, end) <= tol

            case .rectangle, .filledRectangle:
                let rect = CGRect(
                    x: min(start.x, end.x),
                    y: min(start.y, end.y),
                    width: abs(end.x - start.x),
                    height: abs(end.y - start.y)
                )
                let isFilled = (item.shapeFillMode != .outline) || (kind == .filledRectangle)
                if isFilled {
                    return rect.insetBy(dx: -tol, dy: -tol).contains(point)
                }
                let tl = CGPoint(x: rect.minX, y: rect.minY)
                let tr = CGPoint(x: rect.maxX, y: rect.minY)
                let br = CGPoint(x: rect.maxX, y: rect.maxY)
                let bl = CGPoint(x: rect.minX, y: rect.maxY)
                if distance(point, toSegment: tl, tr) <= tol { return true }
                if distance(point, toSegment: tr, br) <= tol { return true }
                if distance(point, toSegment: br, bl) <= tol { return true }
                if distance(point, toSegment: bl, tl) <= tol { return true }
                return false

            case .ellipse:
                let rect = CGRect(
                    x: min(start.x, end.x),
                    y: min(start.y, end.y),
                    width: abs(end.x - start.x),
                    height: abs(end.y - start.y)
                )
                let a = rect.width * 0.5
                let b = rect.height * 0.5
                if a < 1.0 || b < 1.0 {
                    return rect.insetBy(dx: -tol, dy: -tol).contains(point)
                }
                let dx = point.x - rect.midX
                let dy = point.y - rect.midY
                let isFilled = (item.shapeFillMode != .outline)
                if isFilled {
                    let ea = a + tol
                    let eb = b + tol
                    let nx = dx / ea
                    let ny = dy / eb
                    return (nx * nx + ny * ny) <= 1.0
                }
                guard rect.insetBy(dx: -tol, dy: -tol).contains(point) else { return false }
                let nx = dx / a
                let ny = dy / b
                let r = hypot(nx, ny)
                let approxDist = abs(r - 1.0) * min(a, b)
                return approxDist <= tol
            }

        case let .arrow(start, control, end, _, _, lineWidth):
            let tol = strokeTol(lineWidth * 1.2)
            if let cp = control {
                let steps = 24
                var prev = start
                for i in 1...steps {
                    let t = CGFloat(i) / CGFloat(steps)
                    let inv = 1.0 - t
                    let invSq = inv * inv
                    let twoInvT = 2.0 * inv * t
                    let tSq = t * t
                    let bx = invSq * start.x + twoInvT * cp.x + tSq * end.x
                    let by = invSq * start.y + twoInvT * cp.y + tSq * end.y
                    let cur = CGPoint(x: bx, y: by)
                    if distance(point, toSegment: prev, cur) <= tol {
                        return true
                    }
                    prev = cur
                }
                return false
            }
            return distance(point, toSegment: start, end) <= tol

        case let .freehand(points, isHighlighter, _, lineWidth):
            guard !points.isEmpty else { return false }
            let effWidth = isHighlighter ? (lineWidth * 3.2) : lineWidth
            let tol = strokeTol(effWidth)
            if points.count == 1 {
                return hypot(point.x - points[0].x, point.y - points[0].y) <= tol
            }
            for i in 0..<(points.count - 1) {
                if distance(point, toSegment: points[i], points[i + 1]) <= tol {
                    return true
                }
            }
            return false

        case let .redact(rect, _, _, _):
            return rect.standardized.insetBy(dx: -basePixelTolerance, dy: -basePixelTolerance).contains(point)

        case let .spotlight(rect, _, _):
            return rect.standardized.insetBy(dx: -basePixelTolerance, dy: -basePixelTolerance).contains(point)

        case let .stickerImage(rect, _, _):
            return rect.standardized.insetBy(dx: -basePixelTolerance, dy: -basePixelTolerance).contains(point)

        case .text:
            return item.boundingBox.insetBy(dx: -basePixelTolerance, dy: -basePixelTolerance).contains(point)

        case let .stepCounter(center, tailTarget, _, _, _, radius):
            let distToCenter = hypot(point.x - center.x, point.y - center.y)
            if distToCenter <= CGFloat(radius) + basePixelTolerance {
                return true
            }
            if let tail = tailTarget {
                return distance(point, toSegment: center, tail) <= basePixelTolerance + 4.0
            }
            return false

        case let .loupe(center, radius, _, _):
            let distToCenter = hypot(point.x - center.x, point.y - center.y)
            return distToCenter <= CGFloat(radius) + basePixelTolerance
        }
    }

    private static func distance(_ p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let abx = b.x - a.x
        let aby = b.y - a.y
        let lenSq = abx * abx + aby * aby
        if lenSq <= 0.0001 {
            return hypot(p.x - a.x, p.y - a.y)
        }
        let apx = p.x - a.x
        let apy = p.y - a.y
        let rawT = (apx * abx + apy * aby) / lenSq
        let t = min(max(rawT, 0.0), 1.0)
        let projX = a.x + t * abx
        let projY = a.y + t * aby
        return hypot(p.x - projX, p.y - projY)
    }
}
