import Foundation
import CoreGraphics
import CoreImage
import AppKit
import LShotCore
import LShotGraphics

/// Stateless non-destructive compositor rendering a `.lshot` record + `AnnotationDocument` vector tree
/// into a crisp final `CGImage` (supporting 3-way window backgrounds, transforms, blur/pixelate, spotlight, loupe, and Background framing).
public enum AnnotationRenderer {
    public static func render(
        record: HistoryRecord,
        document: AnnotationDocument,
        store: BundleStore = .shared,
        addHairlineBorder: Bool = false
    ) -> CGImage? {
        // 1. Resolve base image according to WindowBackdropMode
        let baseRaw: CGImage?
        if record.manifest.hasIsolatedWindowLayer {
            switch document.backgroundStyle.windowBackdropMode {
            case .originalDesktop:
                baseRaw = store.loadCGImage(at: record.compositeImageURL)
            case .transparent, .styled:
                baseRaw = store.loadCGImage(at: record.isolatedWindowImageURL)
                    ?? store.loadCGImage(at: record.compositeImageURL)
            }
        } else if record.manifest.isTiledScrolling && !record.manifest.tileFilenames.isEmpty {
            let buffer = TiledStripBuffer(axis: .vertical)
            for name in record.manifest.tileFilenames {
                let url = record.tilesDirectoryURL.appendingPathComponent(name)
                if let tile = store.loadCGImage(at: url) {
                    buffer.appendStrip(tile)
                }
            }
            baseRaw = buffer.assembleFullImage() ?? store.loadCGImage(at: record.compositeImageURL)
        } else {
            baseRaw = store.loadCGImage(at: record.compositeImageURL)
        }

        guard let base = baseRaw else { return nil }
        return render(
            baseImage: base,
            isIsolatedWindow: record.manifest.hasIsolatedWindowLayer && document.backgroundStyle.windowBackdropMode != .originalDesktop,
            omitDefaultWindowShadow: record.manifest.omitWindowShadowByDefault,
            backingScale: record.manifest.backingScaleFactor,
            bundleURL: record.bundleURL,
            document: document,
            addHairlineBorder: addHairlineBorder
        )
    }

    public static func render(
        baseImage: CGImage,
        isIsolatedWindow: Bool = false,
        omitDefaultWindowShadow: Bool = false,
        backingScale: Double = 2.0,
        bundleURL: URL? = nil,
        document: AnnotationDocument,
        addHairlineBorder: Bool = false
    ) -> CGImage {
        // Step 1: Apply Crop & Outward Canvas Expansion
        var working = applyCropAndExpansion(to: baseImage, cropRect: document.cropRect, expansion: document.canvasExpansion)

        // Step 2: Apply Rotation & Flip + Resize
        working = applyOrientationAndResize(
            to: working,
            quarterTurnsCW: document.quarterTurnsClockwise,
            flipH: document.flipHorizontal,
            flipV: document.flipVertical,
            targetWidth: document.resizedPixelWidth,
            targetHeight: document.resizedPixelHeight
        )

        // Step 3: Draw pixel-level Redactions (Pixelate / Secure Pixelate / Blur / Secure Blur / Solid), Spotlights, Loupes, and Vector Shapes
        working = renderAnnotations(onto: working, items: document.items, bundleURL: bundleURL)

        // Step 4: Apply Background Tool framing or transparent window parametric shadow
        let bg = document.backgroundStyle
        if bg.windowBackdropMode == .styled || bg.hasStyledFraming {
            working = applyBackgroundFraming(to: working, style: bg, scale: backingScale)
        } else if isIsolatedWindow && bg.windowBackdropMode == .transparent && !omitDefaultWindowShadow {
            working = ScreenSnapshotServiceShadowHelper.renderSoftShadow(around: working, scale: backingScale, intensity: bg.shadowIntensity)
        }

        if addHairlineBorder {
            working = apply1pxHairlineBorder(to: working)
        }

        return working
    }

    // MARK: - Geometry Transforms (Top-Left Pixel Coordinate System)

    private static func applyCropAndExpansion(
        to image: CGImage,
        cropRect: CGRect?,
        expansion: EdgeInsetsModel
    ) -> CGImage {
        var current = image
        if let crop = cropRect {
            let clamped = crop.intersection(CGRect(x: 0, y: 0, width: current.width, height: current.height))
            if clamped.width >= 4 && clamped.height >= 4, let sub = current.cropping(to: clamped) {
                current = sub
            }
        }

        let top = max(0, Int(round(expansion.top)))
        let left = max(0, Int(round(expansion.leading)))
        let bottom = max(0, Int(round(expansion.bottom)))
        let right = max(0, Int(round(expansion.trailing)))
        guard top > 0 || left > 0 || bottom > 0 || right > 0 else { return current }

        let outW = current.width + left + right
        let outH = current.height + top + bottom
        let fill = ImageExporter.sampleEdgeDominantColor(of: current)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return current }
        ctx.setFillColor(fill.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        ctx.draw(current, in: CGRect(x: left, y: bottom, width: current.width, height: current.height))
        return ctx.makeImage() ?? current
    }

    private static func applyOrientationAndResize(
        to image: CGImage,
        quarterTurnsCW: Int,
        flipH: Bool,
        flipV: Bool,
        targetWidth: Int?,
        targetHeight: Int?
    ) -> CGImage {
        let turns = ((quarterTurnsCW % 4) + 4) % 4
        let swapped = (turns % 2 == 1)
        let baseW = swapped ? image.height : image.width
        let baseH = swapped ? image.width : image.height
        let outW = max(1, targetWidth ?? baseW)
        let outH = max(1, targetHeight ?? baseH)

        guard turns != 0 || flipH || flipV || outW != image.width || outH != image.height else {
            return image
        }

        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }

        ctx.interpolationQuality = .high
        ctx.translateBy(x: CGFloat(outW) * 0.5, y: CGFloat(outH) * 0.5)
        if flipH { ctx.scaleBy(x: -1, y: 1) }
        if flipV { ctx.scaleBy(x: 1, y: -1) }
        if turns != 0 {
            ctx.rotate(by: -CGFloat(turns) * (.pi * 0.5))
        }
        let drawW = swapped ? CGFloat(outH) : CGFloat(outW)
        let drawH = swapped ? CGFloat(outW) : CGFloat(outH)
        ctx.draw(image, in: CGRect(x: -drawW * 0.5, y: -drawH * 0.5, width: drawW, height: drawH))
        return ctx.makeImage() ?? image
    }

    // MARK: - Annotation Tree Rendering (Flipped Top-Left Coordinates)

    private static func renderAnnotations(
        onto image: CGImage,
        items: [AnnotationItem],
        bundleURL: URL?
    ) -> CGImage {
        guard !items.isEmpty else { return image }
        let w = image.width
        let h = image.height
        var currentImage = image

        // Pass A: Apply Blur & Pixelate redactions onto underlying pixels first
        for item in items {
            if case let .redact(rect, style, intensity, _) = item.payload, style != .solid {
                currentImage = applyPixelFilterRedaction(to: currentImage, topLeftRect: rect, style: style, intensity: intensity)
            }
        }

        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return currentImage }

        // Draw base image in standard CG bottom-left space first
        ctx.draw(currentImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Flip context to top-left origin so all vector coordinates match natural UI/screen coordinates
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)

        // Pass B: Multi-region Spotlight dimming mask (adjustable 25%~85% opacity)
        let spotlights = items.compactMap { item -> (CGRect, Bool, Double, Double)? in
            if case let .spotlight(r, ell, cr) = item.payload {
                return (r.standardized, ell, cr, item.spotlightDimOpacity)
            }
            return nil
        }
        if !spotlights.isEmpty {
            let dimAlpha = min(max(spotlights.last?.3 ?? 0.58, 0.20), 0.90)
            ctx.saveGState()
            let maskPath = CGMutablePath()
            maskPath.addRect(CGRect(x: 0, y: 0, width: w, height: h))
            for (r, isEllipse, cr, _) in spotlights {
                if isEllipse {
                    maskPath.addEllipse(in: r)
                } else {
                    maskPath.addRoundedRect(in: r, cornerWidth: min(cr, r.width * 0.5), cornerHeight: min(cr, r.height * 0.5))
                }
            }
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: dimAlpha))
            ctx.addPath(maskPath)
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()
        }

        // Pass C: Vector layers, Solid Redactions, Magnifier Loupes, Text, Step Counters, Stickers
        for item in items {
            switch item.payload {
            case let .redact(rect, style, _, solidColor):
                if style == .solid {
                    ctx.saveGState()
                    ctx.setFillColor(solidColor.cgColor)
                    let path = CGPath(roundedRect: rect.standardized, cornerWidth: 4, cornerHeight: 4, transform: nil)
                    ctx.addPath(path)
                    ctx.fillPath()
                    ctx.restoreGState()
                }

            case .spotlight:
                break // Handled in Pass B

            case let .loupe(center, radius, mag, borderColor):
                drawMagnifierLoupe(in: ctx, sourceImage: currentImage, center: center, radius: radius, magnification: mag, borderColor: borderColor, hasShadow: item.hasShadow)

            case let .arrow(start, control, end, isDouble, color, lineWidth):
                drawArrow(
                    in: ctx,
                    start: start,
                    control: control,
                    end: end,
                    isDouble: isDouble,
                    bodyStyle: item.arrowBodyStyle,
                    dashPattern: item.dashPattern,
                    hasShadow: item.hasShadow,
                    color: color,
                    lineWidth: lineWidth
                )

            case let .shape(kind, start, end, cornerRadius, color, lineWidth):
                drawShape(
                    in: ctx,
                    kind: kind,
                    fillMode: item.shapeFillMode,
                    dashPattern: item.dashPattern,
                    hasShadow: item.hasShadow,
                    start: start,
                    end: end,
                    cornerRadius: cornerRadius,
                    color: color,
                    lineWidth: lineWidth
                )

            case let .freehand(points, isHighlighter, color, lineWidth):
                drawFreehand(
                    in: ctx,
                    points: points,
                    isHighlighter: isHighlighter,
                    dashPattern: item.dashPattern,
                    hasShadow: item.hasShadow,
                    color: color,
                    lineWidth: lineWidth
                )

            case let .stepCounter(center, tail, number, useLetters, color, radius):
                drawStepCounter(in: ctx, center: center, tail: tail, number: number, useLetters: useLetters, color: color, radius: radius, hasShadow: item.hasShadow)

            case let .text(origin, text, fontSize, textColor, pillFill, hasOutline):
                drawRichText(
                    in: ctx,
                    origin: origin,
                    text: text,
                    fontSize: fontSize,
                    textColor: textColor,
                    pillFill: pillFill,
                    hasOutline: hasOutline,
                    boxStyle: item.textBoxStyle,
                    hasShadow: item.hasShadow
                )

            case let .stickerImage(rect, filename, opacity):
                if let bundleURL {
                    let imgURL = bundleURL.appendingPathComponent(filename)
                    if let sticker = BundleStore.shared.loadCGImage(at: imgURL) {
                        ctx.saveGState()
                        ctx.setAlpha(opacity)
                        if item.hasShadow {
                            ctx.setShadow(offset: CGSize(width: 0, height: 4), blur: 10, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.28))
                        }
                        // Unflip locally for CGImage drawing
                        let r = rect.standardized
                        ctx.translateBy(x: r.minX, y: r.maxY)
                        ctx.scaleBy(x: 1, y: -1)
                        ctx.draw(sticker, in: CGRect(x: 0, y: 0, width: r.width, height: r.height))
                        ctx.restoreGState()
                    }
                }
            }
        }

        ctx.restoreGState()
        return ctx.makeImage() ?? currentImage
    }

    // MARK: - Pixelate, Blur & Anti-AI-Deconvolution Secure Redaction (ADR-18)

    private static func applyPixelFilterRedaction(
        to image: CGImage,
        topLeftRect: CGRect,
        style: RedactStyle,
        intensity: Double
    ) -> CGImage {
        let r = topLeftRect.standardized.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard r.width >= 2 && r.height >= 2 else { return image }

        let clampedIntensity = min(max(intensity, 0.10), 1.0)
        // Continuous 10% ~ 100% scale: 4px (fine mosaic) up to 48px (coarse heavy mosaic)
        let blockScale = 4.0 + clampedIntensity * 44.0
        let blurRadius = 4.0 + clampedIntensity * 41.0

        var workingSource = image
        if style == .securePixelate || style == .secureBlur {
            workingSource = scrambleRegionAgainstDeconvolution(in: image, topLeftRect: r, cellSpan: max(4, Int(round(blockScale))))
        }

        // CIImage uses bottom-left origin
        let ciRect = CGRect(x: r.minX, y: CGFloat(workingSource.height) - r.maxY, width: r.width, height: r.height)
        let ciInput = CIImage(cgImage: workingSource)
        let clamped = ciInput.clampedToExtent()

        let filtered: CIImage?
        switch style {
        case .smoothBlur, .secureBlur:
            let filter = CIFilter(name: "CIGaussianBlur")
            filter?.setValue(clamped, forKey: kCIInputImageKey)
            filter?.setValue(blurRadius, forKey: kCIInputRadiusKey)
            filtered = filter?.outputImage?.cropped(to: ciRect)
        case .pixelate, .securePixelate:
            let filter = CIFilter(name: "CIPixellate")
            filter?.setValue(clamped, forKey: kCIInputImageKey)
            filter?.setValue(blockScale, forKey: kCIInputScaleKey)
            filtered = filter?.outputImage?.cropped(to: ciRect)
        case .solid:
            filtered = nil
        }

        guard let regionCI = filtered else { return workingSource }
        let baseCI = CIImage(cgImage: image)
        let composited = regionCI.composited(over: baseCI).cropped(to: baseCI.extent)
        return MetalShaderEngine.shared.ciContext.createCGImage(composited, from: baseCI.extent) ?? workingSource
    }

    /// Deterministically permutes pixels & injects sub-block luminance noise inside `topLeftRect` prior to mosaic/blur.
    /// Seeded by region coordinates so interactive 60fps previews never flicker while irreversibly breaking AI deconvolution.
    private static func scrambleRegionAgainstDeconvolution(
        in image: CGImage,
        topLeftRect: CGRect,
        cellSpan: Int
    ) -> CGImage {
        let rx = max(0, Int(floor(topLeftRect.minX)))
        let ry = max(0, Int(floor(topLeftRect.minY)))
        let rw = min(image.width - rx, Int(ceil(topLeftRect.width)))
        let rh = min(image.height - ry, Int(ceil(topLeftRect.height)))
        guard rw >= 2 && rh >= 2,
              let sub = image.cropping(to: CGRect(x: rx, y: ry, width: rw, height: rh)) else {
            return image
        }

        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bytesPerRow = rw * 4
        var srcBuf = [UInt8](repeating: 0, count: rh * bytesPerRow)
        guard let subCtx = CGContext(
            data: &srcBuf,
            width: rw,
            height: rh,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        subCtx.draw(sub, in: CGRect(x: 0, y: 0, width: rw, height: rh))

        var dstBuf = srcBuf
        let h1 = UInt64(rx) &* 73_856_093
        let h2 = UInt64(ry) &* 19_349_663
        let h3 = UInt64(rw) &* 83_492_791
        let h4 = UInt64(cellSpan) &* 26_544_357
        var seed: UInt64 = h1 ^ h2 ^ h3 ^ h4
        if seed == 0 { seed = 0x9E37_79B9_7F4A_7C15 }

        @inline(__always)
        func nextRand() -> UInt64 {
            seed &+= 0x9E37_79B9_7F4A_7C15
            var z = seed
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        let radius = max(3, Int(Double(cellSpan) * 1.35))
        for y in 0..<rh {
            for x in 0..<rw {
                let r1 = nextRand()
                let dx = Int(r1 % UInt64(radius * 2 + 1)) - radius
                let dy = Int((r1 >> 16) % UInt64(radius * 2 + 1)) - radius
                let sx = min(max(x + dx, 0), rw - 1)
                let sy = min(max(y + dy, 0), rh - 1)
                let sOff = sy * bytesPerRow + sx * 4
                let dOff = y * bytesPerRow + x * 4
                let jitter = Int((r1 >> 32) % 37) - 18
                dstBuf[dOff] = UInt8(clamping: Int(srcBuf[sOff]) + jitter)
                dstBuf[dOff + 1] = UInt8(clamping: Int(srcBuf[sOff + 1]) + jitter)
                dstBuf[dOff + 2] = UInt8(clamping: Int(srcBuf[sOff + 2]) + jitter)
                dstBuf[dOff + 3] = srcBuf[sOff + 3]
            }
        }

        guard let scrambledSubCtx = CGContext(
            data: &dstBuf,
            width: rw,
            height: rh,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let scrambledSub = scrambledSubCtx.makeImage() else {
            return image
        }

        guard let fullCtx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        fullCtx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let cgBottomY = image.height - ry - rh
        fullCtx.draw(scrambledSub, in: CGRect(x: rx, y: cgBottomY, width: rw, height: rh))
        return fullCtx.makeImage() ?? image
    }

    // MARK: - Tapered & Classic Arrows, Dashed Lines, and Highlight Shapes

    private static func applyDashPattern(_ pattern: StrokeDashPattern, lineWidth: CGFloat, in ctx: CGContext) {
        switch pattern {
        case .solid:
            ctx.setLineDash(phase: 0, lengths: [])
        case .dashed:
            ctx.setLineDash(phase: 0, lengths: [max(6, lineWidth * 2.5), max(4, lineWidth * 1.7)])
        case .dotted:
            ctx.setLineCap(.round)
            ctx.setLineDash(phase: 0, lengths: [0.2, max(4, lineWidth * 2.1)])
        }
    }

    private static func drawArrow(
        in ctx: CGContext,
        start: CGPoint,
        control: CGPoint?,
        end: CGPoint,
        isDouble: Bool,
        bodyStyle: ArrowBodyStyle,
        dashPattern: StrokeDashPattern,
        hasShadow: Bool,
        color: RGBAColor,
        lineWidth: Double
    ) {
        let lw = CGFloat(max(lineWidth, 1.5))
        let dist = hypot(end.x - start.x, end.y - start.y)
        guard dist >= 2.0 else { return }

        let headLen = min(max(13.0, lw * 3.8), dist * 0.58)
        let headSpread: CGFloat = .pi / 5.8

        ctx.saveGState()
        if hasShadow {
            ctx.setShadow(offset: CGSize(width: 0, height: 2.5), blur: 5.5, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.30))
        }
        ctx.setStrokeColor(color.cgColor)
        ctx.setFillColor(color.cgColor)

        // End & Start arrowhead tangents
        let refEnd = control ?? start
        let endAngle = atan2(end.y - refEnd.y, end.x - refEnd.x)
        let refStart = control ?? end
        let startAngle = atan2(start.y - refStart.y, start.x - refStart.x)

        if bodyStyle == .tapered && dashPattern == .solid {
            // Tapered Arrow: thin tail seamlessly widening into swept arrowhead neck
            let samples = 28
            let approxLen = max(dist, 1)
            let tStart: CGFloat = isDouble ? min(0.32, (headLen * 0.62) / approxLen) : 0.0
            let tEnd: CGFloat = max(tStart + 0.05, 1.0 - min(0.38, (headLen * 0.62) / approxLen))

            let tailHalfW = max(0.85, lw * 0.20)
            let neckHalfW = max(1.9, lw * 0.78)

            var leftSide: [CGPoint] = []
            var rightSide: [CGPoint] = []
            leftSide.reserveCapacity(samples + 1)
            rightSide.reserveCapacity(samples + 1)

            for i in 0...samples {
                let u = CGFloat(i) / CGFloat(samples)
                let t = tStart + (tEnd - tStart) * u
                let pt = quadPoint(t: t, s: start, c: control, e: end)
                let tan = quadTangent(t: t, s: start, c: control, e: end)
                let len = max(hypot(tan.x, tan.y), 0.0001)
                let nx = -tan.y / len
                let ny = tan.x / len

                let halfW: CGFloat
                if isDouble {
                    // Symmetric double-headed taper: sleek waist in the middle, wide at both necks
                    let waist = abs(u - 0.5) * 2.0
                    halfW = tailHalfW * 1.45 + (neckHalfW - tailHalfW * 1.45) * waist
                } else {
                    halfW = tailHalfW + (neckHalfW - tailHalfW) * pow(u, 0.88)
                }

                leftSide.append(CGPoint(x: pt.x + nx * halfW, y: pt.y + ny * halfW))
                rightSide.append(CGPoint(x: pt.x - nx * halfW, y: pt.y - ny * halfW))
            }

            ctx.beginPath()
            if let first = leftSide.first {
                ctx.move(to: first)
                for p in leftSide.dropFirst() { ctx.addLine(to: p) }
                for p in rightSide.reversed() { ctx.addLine(to: p) }
                ctx.closePath()
                ctx.fillPath()
            }
            if !isDouble {
                ctx.fillEllipse(in: CGRect(x: start.x - tailHalfW, y: start.y - tailHalfW, width: tailHalfW * 2, height: tailHalfW * 2))
            }
        } else {
            ctx.setLineWidth(lw)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            applyDashPattern(dashPattern, lineWidth: lw, in: ctx)

            let shaftEnd = CGPoint(x: end.x - headLen * 0.55 * cos(endAngle), y: end.y - headLen * 0.55 * sin(endAngle))
            let shaftStart = isDouble
                ? CGPoint(x: start.x - headLen * 0.55 * cos(startAngle), y: start.y - headLen * 0.55 * sin(startAngle))
                : start

            ctx.beginPath()
            ctx.move(to: shaftStart)
            if let cp = control {
                ctx.addQuadCurve(to: shaftEnd, control: cp)
            } else {
                ctx.addLine(to: shaftEnd)
            }
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
        }

        fillArrowhead(in: ctx, tip: end, angle: endAngle, length: headLen, spread: headSpread)
        if isDouble {
            fillArrowhead(in: ctx, tip: start, angle: startAngle, length: headLen, spread: headSpread)
        }
        ctx.restoreGState()
    }

    private static func quadPoint(t: CGFloat, s: CGPoint, c: CGPoint?, e: CGPoint) -> CGPoint {
        guard let c else {
            return CGPoint(x: s.x + (e.x - s.x) * t, y: s.y + (e.y - s.y) * t)
        }
        let mt = 1.0 - t
        return CGPoint(
            x: mt * mt * s.x + 2 * mt * t * c.x + t * t * e.x,
            y: mt * mt * s.y + 2 * mt * t * c.y + t * t * e.y
        )
    }

    private static func quadTangent(t: CGFloat, s: CGPoint, c: CGPoint?, e: CGPoint) -> CGPoint {
        guard let c else {
            return CGPoint(x: e.x - s.x, y: e.y - s.y)
        }
        let mt = 1.0 - t
        return CGPoint(
            x: 2 * mt * (c.x - s.x) + 2 * t * (e.x - c.x),
            y: 2 * mt * (c.y - s.y) + 2 * t * (e.y - c.y)
        )
    }

    private static func fillArrowhead(in ctx: CGContext, tip: CGPoint, angle: CGFloat, length: CGFloat, spread: CGFloat) {
        let p1 = CGPoint(x: tip.x - length * cos(angle - spread), y: tip.y - length * sin(angle - spread))
        let p2 = CGPoint(x: tip.x - length * cos(angle + spread), y: tip.y - length * sin(angle + spread))
        let back = CGPoint(x: tip.x - length * 0.74 * cos(angle), y: tip.y - length * 0.74 * sin(angle))
        ctx.beginPath()
        ctx.move(to: tip)
        ctx.addLine(to: p1)
        ctx.addLine(to: back)
        ctx.addLine(to: p2)
        ctx.closePath()
        ctx.fillPath()
    }

    private static func drawShape(
        in ctx: CGContext,
        kind: ShapeGeometryKind,
        fillMode: ShapeFillMode,
        dashPattern: StrokeDashPattern,
        hasShadow: Bool,
        start: CGPoint,
        end: CGPoint,
        cornerRadius: Double,
        color: RGBAColor,
        lineWidth: Double
    ) {
        let lw = CGFloat(max(lineWidth, 1.5))
        ctx.saveGState()
        if hasShadow && fillMode != .highlightTint {
            ctx.setShadow(offset: CGSize(width: 0, height: 2.5), blur: 5.5, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.26))
        }
        ctx.setStrokeColor(color.cgColor)
        ctx.setFillColor(color.cgColor)
        ctx.setLineWidth(lw)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        applyDashPattern(dashPattern, lineWidth: lw, in: ctx)

        let rect = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )

        let effectiveFill: ShapeFillMode = (kind == .filledRectangle && fillMode == .outline) ? .solid : fillMode

        switch kind {
        case .line:
            ctx.beginPath()
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()

        case .rectangle, .filledRectangle:
            let cr = min(CGFloat(max(0, cornerRadius)), min(rect.width, rect.height) * 0.5)
            let path = CGPath(roundedRect: rect, cornerWidth: cr, cornerHeight: cr, transform: nil)
            switch effectiveFill {
            case .outline:
                ctx.addPath(path)
                ctx.strokePath()
            case .solid:
                ctx.addPath(path)
                ctx.fillPath()
            case .highlightTint:
                // 18% soft tinted highlight region + crisp border
                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: 0, color: nil)
                ctx.setFillColor(RGBAColor(r: color.r, g: color.g, b: color.b, a: 0.18 * color.a).cgColor)
                ctx.addPath(path)
                ctx.fillPath()
                ctx.restoreGState()
                ctx.addPath(path)
                ctx.strokePath()
            }

        case .ellipse:
            switch effectiveFill {
            case .outline:
                ctx.strokeEllipse(in: rect)
            case .solid:
                ctx.fillEllipse(in: rect)
            case .highlightTint:
                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: 0, color: nil)
                ctx.setFillColor(RGBAColor(r: color.r, g: color.g, b: color.b, a: 0.18 * color.a).cgColor)
                ctx.fillEllipse(in: rect)
                ctx.restoreGState()
                ctx.strokeEllipse(in: rect)
            }
        }
        ctx.restoreGState()
    }

    private static func drawFreehand(
        in ctx: CGContext,
        points: [CGPoint],
        isHighlighter: Bool,
        dashPattern: StrokeDashPattern,
        hasShadow: Bool,
        color: RGBAColor,
        lineWidth: Double
    ) {
        guard points.count >= 2 else { return }
        ctx.saveGState()
        let lw: CGFloat
        if isHighlighter {
            ctx.setBlendMode(.multiply)
            ctx.setAlpha(0.42)
            lw = CGFloat(max(lineWidth * 3.2, 16))
        } else {
            lw = CGFloat(max(lineWidth, 1.5))
            if hasShadow {
                ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 4, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.24))
            }
            applyDashPattern(dashPattern, lineWidth: lw, in: ctx)
        }
        ctx.setLineWidth(lw)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        ctx.beginPath()
        ctx.move(to: points[0])
        for i in 1..<points.count {
            let mid = CGPoint(x: (points[i - 1].x + points[i].x) * 0.5, y: (points[i - 1].y + points[i].y) * 0.5)
            ctx.addQuadCurve(to: mid, control: points[i - 1])
        }
        if let last = points.last {
            ctx.addLine(to: last)
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawStepCounter(
        in ctx: CGContext,
        center: CGPoint,
        tail: CGPoint?,
        number: Int,
        useLetters: Bool,
        color: RGBAColor,
        radius: Double,
        hasShadow: Bool
    ) {
        let r = CGFloat(max(radius, 12))
        ctx.saveGState()
        if hasShadow {
            ctx.setShadow(offset: CGSize(width: 0, height: 3), blur: 6, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.30))
        }
        ctx.setFillColor(color.cgColor)

        if let tail {
            let angle = atan2(tail.y - center.y, tail.x - center.x)
            let p1 = CGPoint(x: center.x + r * 0.72 * cos(angle - 0.5), y: center.y + r * 0.72 * sin(angle - 0.5))
            let p2 = CGPoint(x: center.x + r * 0.72 * cos(angle + 0.5), y: center.y + r * 0.72 * sin(angle + 0.5))
            ctx.beginPath()
            ctx.move(to: p1)
            ctx.addLine(to: tail)
            ctx.addLine(to: p2)
            ctx.closePath()
            ctx.fillPath()
        }

        let circle = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        ctx.fillEllipse(in: circle)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.92))
        ctx.setLineWidth(2.0)
        ctx.strokeEllipse(in: circle)
        ctx.restoreGState()

        let label: String
        if useLetters && number >= 1 && number <= 26 {
            label = String(UnicodeScalar(64 + number)!)
        } else {
            label = "\(number)"
        }
        drawFlippedAttributedText(
            label,
            in: ctx,
            font: NSFont.systemFont(ofSize: r * 1.05, weight: .bold),
            color: .white,
            centeredIn: circle
        )
    }

    private static func drawRichText(
        in ctx: CGContext,
        origin: CGPoint,
        text: String,
        fontSize: Double,
        textColor: RGBAColor,
        pillFill: RGBAColor?,
        hasOutline: Bool,
        boxStyle: TextBoxStyle,
        hasShadow: Bool
    ) {
        let font = NSFont.systemFont(ofSize: CGFloat(max(fontSize, 10)), weight: .semibold)
        let primaryColor = pillFill ?? textColor

        let resolvedFgColor: NSColor
        switch boxStyle {
        case .pillSolid:
            let lum = 0.2126 * primaryColor.r + 0.7152 * primaryColor.g + 0.0722 * primaryColor.b
            resolvedFgColor = lum > 0.72 ? NSColor.black : NSColor.white
        case .pillTranslucent:
            resolvedFgColor = NSColor.white
        case .outlined, .plain:
            resolvedFgColor = textColor.nsColor
        }

        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: resolvedFgColor
        ]
        if boxStyle == .outlined || (hasOutline && pillFill == nil && boxStyle != .plain) {
            attrs[.strokeColor] = NSColor.black.withAlphaComponent(0.82)
            attrs[.strokeWidth] = -3.0
        }
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let sz = attrStr.size()
        let padX: CGFloat = (boxStyle == .plain || boxStyle == .outlined) ? 4 : 13
        let padY: CGFloat = (boxStyle == .plain || boxStyle == .outlined) ? 2 : 7
        let box = CGRect(x: origin.x, y: origin.y, width: sz.width + padX * 2, height: sz.height + padY * 2)

        switch boxStyle {
        case .pillSolid:
            ctx.saveGState()
            if hasShadow {
                ctx.setShadow(offset: CGSize(width: 0, height: 2.5), blur: 6, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.28))
            }
            ctx.setFillColor(primaryColor.cgColor)
            ctx.addPath(CGPath(roundedRect: box, cornerWidth: 9, cornerHeight: 9, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()

        case .pillTranslucent:
            ctx.saveGState()
            if hasShadow {
                ctx.setShadow(offset: CGSize(width: 0, height: 2.5), blur: 6, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.24))
            }
            let path = CGPath(roundedRect: box, cornerWidth: 9, cornerHeight: 9, transform: nil)
            ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.74))
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(RGBAColor(r: primaryColor.r, g: primaryColor.g, b: primaryColor.b, a: 0.85).cgColor)
            ctx.setLineWidth(1.6)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()

        case .outlined, .plain:
            break
        }

        ctx.saveGState()
        if boxStyle == .plain && hasShadow {
            ctx.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 3, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35))
        }
        NSGraphicsContext.saveGraphicsState()
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.current = nsCtx
        attrStr.draw(at: CGPoint(x: box.minX + padX, y: box.minY + padY))
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
    }

    private static func drawMagnifierLoupe(
        in ctx: CGContext,
        sourceImage: CGImage,
        center: CGPoint,
        radius: Double,
        magnification: Double,
        borderColor: RGBAColor,
        hasShadow: Bool
    ) {
        let r = CGFloat(max(radius, 24))
        let mag = CGFloat(min(max(magnification, 1.25), 5.0))
        let sampleRadius = r / mag
        let sampleRect = CGRect(
            x: center.x - sampleRadius,
            y: center.y - sampleRadius,
            width: sampleRadius * 2,
            height: sampleRadius * 2
        ).intersection(CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height))

        guard sampleRect.width >= 2, sampleRect.height >= 2,
              let sub = sourceImage.cropping(to: sampleRect) else { return }

        let destRect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        if hasShadow {
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 6), blur: 16, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.38))
            ctx.fillEllipse(in: destRect)
            ctx.restoreGState()
        }

        ctx.saveGState()
        ctx.addEllipse(in: destRect)
        ctx.clip()
        // Unflip locally for CGImage draw
        ctx.translateBy(x: destRect.minX, y: destRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(sub, in: CGRect(x: 0, y: 0, width: destRect.width, height: destRect.height))
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setStrokeColor(borderColor.cgColor)
        ctx.setLineWidth(3.5)
        ctx.strokeEllipse(in: destRect)
        ctx.restoreGState()
    }

    private static func drawFlippedAttributedText(
        _ string: String,
        in ctx: CGContext,
        font: NSFont,
        color: NSColor,
        centeredIn box: CGRect
    ) {
        let attr = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
        let sz = attr.size()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        attr.draw(at: CGPoint(x: box.midX - sz.width * 0.5, y: box.midY - sz.height * 0.5))
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: - Background Tool Framing & Auto-Balance Inset

    public static func applyBackgroundFraming(
        to foreground: CGImage,
        style: BackgroundStyle,
        scale: Double
    ) -> CGImage {
        var cardImage = foreground
        if style.autoBalanceInset {
            let edgeColor = ImageExporter.sampleEdgeDominantColor(of: foreground)
            let insetPx = max(12, Int(round(18.0 * scale)))
            let cw = foreground.width + insetPx * 2
            let ch = foreground.height + insetPx * 2
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            if let insetCtx = CGContext(
                data: nil, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: 0,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                insetCtx.setFillColor(edgeColor.cgColor)
                insetCtx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
                insetCtx.draw(foreground, in: CGRect(x: insetPx, y: insetPx, width: foreground.width, height: foreground.height))
                if let balanced = insetCtx.makeImage() {
                    cardImage = balanced
                }
            }
        }

        let padPx = Int(round(max(style.padding, 0) * scale))
        var canvasW = cardImage.width + padPx * 2
        var canvasH = cardImage.height + padPx * 2

        if let targetRatio = style.aspectRatio.numericRatio {
            let currentRatio = Double(canvasW) / Double(max(canvasH, 1))
            if currentRatio < targetRatio {
                canvasW = Int(round(Double(canvasH) * targetRatio))
            } else if currentRatio > targetRatio {
                canvasH = Int(round(Double(canvasW) / targetRatio))
            }
        }

        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: max(1, canvasW), height: max(1, canvasH), bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return cardImage }

        let fullRect = CGRect(x: 0, y: 0, width: canvasW, height: canvasH)
        drawBackdropFill(style.fillStyle, in: ctx, rect: fullRect)

        let cardRect = CGRect(
            x: CGFloat(canvasW - cardImage.width) * 0.5,
            y: CGFloat(canvasH - cardImage.height) * 0.5,
            width: CGFloat(cardImage.width),
            height: CGFloat(cardImage.height)
        )
        let cornerPx = min(CGFloat(style.cornerRadius * scale), min(cardRect.width, cardRect.height) * 0.5)

        // Pre-clip card image to rounded corners so drop shadow follows exact rounded silhouette
        let clippedCard = clipToRoundedCorners(cardImage, cornerRadius: cornerPx)

        ctx.saveGState()
        if style.shadowIntensity > 0.01 {
            ctx.setShadow(
                offset: CGSize(width: 0, height: -14.0 * scale),
                blur: 34.0 * scale,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: min(style.shadowIntensity, 0.90))
            )
        }
        ctx.draw(clippedCard, in: cardRect)
        ctx.restoreGState()

        if let wmPath = style.watermarkImagePath,
           let wm = BundleStore.shared.loadCGImage(at: URL(fileURLWithPath: wmPath)) {
            ctx.saveGState()
            ctx.setAlpha(style.watermarkOpacity)
            let maxW = CGFloat(canvasW) * 0.14
            let aspect = CGFloat(wm.height) / CGFloat(max(wm.width, 1))
            let wmW = min(CGFloat(wm.width), maxW)
            let wmH = wmW * aspect
            ctx.draw(wm, in: CGRect(x: CGFloat(canvasW) - wmW - 24, y: 20, width: wmW, height: wmH))
            ctx.restoreGState()
        }

        return ctx.makeImage() ?? cardImage
    }

    public static func drawBackdropFill(_ fill: BackdropFillStyle, in ctx: CGContext, rect: CGRect) {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        switch fill {
        case .none:
            break
        case .solid(let color):
            ctx.setFillColor(color.cgColor)
            ctx.fill(rect)
        case .gradient(let preset):
            let stops = preset.gradientStops
            let cgColors = stops.map(\.cgColor) as CFArray
            let locs: [CGFloat] = [0.0, 1.0]
            if let grad = CGGradient(colorsSpace: cs, colors: cgColors, locations: locs) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: rect.minX, y: rect.maxY),
                    end: CGPoint(x: rect.maxX, y: rect.minY),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            }
        case .customImage(let path):
            if let img = BundleStore.shared.loadCGImage(at: URL(fileURLWithPath: path)) {
                ctx.draw(img, in: rect)
            } else {
                drawBackdropFill(.gradient(.oceanBreeze), in: ctx, rect: rect)
            }
        }
    }

    private static func clipToRoundedCorners(_ image: CGImage, cornerRadius: CGFloat) -> CGImage {
        guard cornerRadius > 0.5 else { return image }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        let r = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil))
        ctx.clip()
        ctx.draw(image, in: r)
        return ctx.makeImage() ?? image
    }

    private static func apply1pxHairlineBorder(to image: CGImage) -> CGImage {
        guard image.width >= 4 && image.height >= 4 else { return image }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.draw(image, in: full)
        ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.16))
        ctx.setLineWidth(1.0)
        ctx.stroke(full.insetBy(dx: 0.5, dy: 0.5))
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.20))
        ctx.stroke(full.insetBy(dx: 1.5, dy: 1.5))
        return ctx.makeImage() ?? image
    }
}

private enum ScreenSnapshotServiceShadowHelper {
    static func renderSoftShadow(around image: CGImage, scale: Double, intensity: Double) -> CGImage {
        guard intensity > 0.01 else { return image }
        let margin = Int(round(38.0 * scale))
        let outW = image.width + margin * 2
        let outH = image.height + margin * 2
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        ctx.setShadow(
            offset: CGSize(width: 0, height: -12.0 * scale),
            blur: 26.0 * scale,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: min(intensity, 0.88))
        )
        ctx.draw(image, in: CGRect(x: margin, y: margin, width: image.width, height: image.height))
        return ctx.makeImage() ?? image
    }
}
