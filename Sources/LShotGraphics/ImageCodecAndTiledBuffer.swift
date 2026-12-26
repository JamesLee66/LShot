import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import PDFKit
import AppKit
import LShotCore

/// Handles Retina `@2x` DPI metadata, XDR HDR-to-SDR color normalization, WebP/HEIC,
/// explicit JPEG quality & size estimation, and edge-color auto-balance sampling.
public enum ImageExporter {
    /// Normalizes any captured CGImage (including Extended Dynamic Range XDR display buffers)
    /// into standard Display P3 / sRGB 8-bit SDR so colors never blow out in browsers or chat apps.
    public static func normalizeToSDR(_ image: CGImage, downscaleFactor: Double = 1.0) -> CGImage {
        let outW = max(1, Int(round(Double(image.width) * downscaleFactor)))
        let outH = max(1, Int(round(Double(image.height) * downscaleFactor)))
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        return ctx.makeImage() ?? image
    }

    /// Encodes a `CGImage` into Data for the target format (`PNG`, `JPEG`, `WebP`, `HEIC`, `PDF`).
    public static func encode(
        image: CGImage,
        format: ExportImageFormat,
        jpegQuality: Double = 0.90,
        backingScale: Double = 2.0,
        keepRetina2x: Bool = true
    ) throws -> Data {
        let scaleMultiplier = (!keepRetina2x && backingScale >= 1.9) ? (1.0 / backingScale) : 1.0
        let finalImage = scaleMultiplier < 0.99 ? normalizeToSDR(image, downscaleFactor: scaleMultiplier) : image
        let dpi = (keepRetina2x && backingScale >= 1.9) ? 144.0 : 72.0

        if format == .pdf {
            return try encodeSinglePagePDF(image: finalImage, backingScale: keepRetina2x ? backingScale : 1.0)
        }

        let utiString: String
        switch format {
        case .png: utiString = UTType.png.identifier
        case .jpeg: utiString = UTType.jpeg.identifier
        case .webp: utiString = UTType.webP.identifier
        case .heic: utiString = UTType.heic.identifier
        case .pdf: utiString = UTType.pdf.identifier
        }

        let supportedTypes = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        let activeUTI = supportedTypes.contains(utiString) ? utiString : UTType.png.identifier

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, activeUTI as CFString, 1, nil) else {
            throw BundleStoreError.imageEncodingFailed
        }

        var props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        if format == .jpeg || format == .webp || format == .heic {
            props[kCGImageDestinationLossyCompressionQuality] = min(max(jpegQuality, 0.1), 1.0)
        }
        if format == .jpeg {
            // Composite transparent regions onto white for JPEG
            let opaque = flattenAlpha(of: finalImage, onto: .white)
            CGImageDestinationAddImage(dest, opaque, props as CFDictionary)
        } else {
            CGImageDestinationAddImage(dest, finalImage, props as CFDictionary)
        }

        guard CGImageDestinationFinalize(dest) else {
            // Fallback to PNG if specialized codec fails
            if activeUTI != UTType.png.identifier {
                return try encode(image: finalImage, format: .png, jpegQuality: jpegQuality, backingScale: backingScale, keepRetina2x: keepRetina2x)
            }
            throw BundleStoreError.imageEncodingFailed
        }
        return data as Data
    }

    public static func estimateFormattedByteSize(
        image: CGImage,
        format: ExportImageFormat,
        jpegQuality: Double = 0.90
    ) -> String {
        guard let data = try? encode(image: image, format: format, jpegQuality: jpegQuality) else {
            return "—"
        }
        return ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
    }

    /// Samples the outer 2px perimeter of an image to compute the dominant edge background color
    /// for LShot's "Auto-Balance Edge Inset" framing feature.
    public static func sampleEdgeDominantColor(of image: CGImage) -> RGBAColor {
        let w = min(image.width, 256)
        let h = min(image.height, 256)
        guard w >= 4, h >= 4 else { return .white }

        let bytesPerRow = w * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * h)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return .white
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        var buckets: [UInt32: (count: Int, rSum: Int, gSum: Int, bSum: Int)] = [:]
        func recordPixel(x: Int, y: Int) {
            let offset = y * bytesPerRow + x * 4
            let a = Int(pixels[offset + 3])
            guard a > 200 else { return }
            let r = Int(pixels[offset])
            let g = Int(pixels[offset + 1])
            let b = Int(pixels[offset + 2])
            // Quantize to 4-bit per channel bucket
            let key = UInt32((r >> 4) << 8 | (g >> 4) << 4 | (b >> 4))
            var entry = buckets[key] ?? (0, 0, 0, 0)
            entry.count += 1
            entry.rSum += r
            entry.gSum += g
            entry.bSum += b
            buckets[key] = entry
        }

        for x in 0..<w {
            recordPixel(x: x, y: 0)
            recordPixel(x: x, y: h - 1)
        }
        for y in 1..<(h - 1) {
            recordPixel(x: 0, y: y)
            recordPixel(x: w - 1, y: y)
        }

        guard let best = buckets.values.max(by: { $0.count < $1.count }), best.count > 0 else {
            return .white
        }
        return RGBAColor(
            r: Double(best.rSum) / Double(best.count * 255),
            g: Double(best.gSum) / Double(best.count * 255),
            b: Double(best.bSum) / Double(best.count * 255),
            a: 1.0
        )
    }

    public static func flattenAlpha(of image: CGImage, onto background: RGBAColor) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return image }
        ctx.setFillColor(background.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage() ?? image
    }

    private static func encodeSinglePagePDF(image: CGImage, backingScale: Double) throws -> Data {
        let pageWidth = CGFloat(Double(image.width) / max(backingScale, 1.0))
        let pageHeight = CGFloat(Double(image.height) / max(backingScale, 1.0))
        var mediaBox = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
        let pdfData = NSMutableData()
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let pdfCtx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw BundleStoreError.imageEncodingFailed
        }
        pdfCtx.beginPDFPage(nil)
        pdfCtx.draw(image, in: mediaBox)
        pdfCtx.endPDFPage()
        pdfCtx.closePDF()
        return pdfData as Data
    }
}

/// Tiled strip storage breaking past Metal's 16,384px texture ceiling for ultra-long vertical & horizontal scrolling captures,
/// with smart inter-line whitespace multi-page PDF pagination.
public final class TiledStripBuffer: @unchecked Sendable {
    public enum Axis: String, Codable, Sendable {
        case vertical
        case horizontal
    }

    public let axis: Axis
    public let tileMaxSpan: Int
    public private(set) var tiles: [CGImage] = []

    public init(axis: Axis = .vertical, tileMaxSpan: Int = 4096) {
        self.axis = axis
        self.tileMaxSpan = max(tileMaxSpan, 512)
    }

    public var totalPixelWidth: Int {
        switch axis {
        case .vertical: return tiles.first?.width ?? 0
        case .horizontal: return tiles.reduce(0) { $0 + $1.width }
        }
    }

    public var totalPixelHeight: Int {
        switch axis {
        case .vertical: return tiles.reduce(0) { $0 + $1.height }
        case .horizontal: return tiles.first?.height ?? 0
        }
    }

    public func removeAllTiles() {
        tiles.removeAll()
    }

    public func appendStrip(_ strip: CGImage) {
        guard strip.width > 0 && strip.height > 0 else { return }
        guard let last = tiles.last else {
            splitAndAppend(strip)
            return
        }

        let currentSpan = (axis == .vertical) ? last.height : last.width
        let incomingSpan = (axis == .vertical) ? strip.height : strip.width
        if currentSpan + incomingSpan <= tileMaxSpan {
            if let merged = Self.concat(last, strip, axis: axis) {
                tiles[tiles.count - 1] = merged
            }
        } else {
            let room = tileMaxSpan - currentSpan
            if room > 0 {
                let firstRect = (axis == .vertical)
                    ? CGRect(x: 0, y: 0, width: strip.width, height: room)
                    : CGRect(x: 0, y: 0, width: room, height: strip.height)
                let remRect = (axis == .vertical)
                    ? CGRect(x: 0, y: room, width: strip.width, height: incomingSpan - room)
                    : CGRect(x: room, y: 0, width: incomingSpan - room, height: strip.height)
                if let head = strip.cropping(to: firstRect),
                   let merged = Self.concat(last, head, axis: axis) {
                    tiles[tiles.count - 1] = merged
                }
                if let tail = strip.cropping(to: remRect) {
                    splitAndAppend(tail)
                }
            } else {
                splitAndAppend(strip)
            }
        }
    }

    private func splitAndAppend(_ img: CGImage) {
        let span = (axis == .vertical) ? img.height : img.width
        var offset = 0
        while offset < span {
            let chunk = min(tileMaxSpan, span - offset)
            let rect = (axis == .vertical)
                ? CGRect(x: 0, y: offset, width: img.width, height: chunk)
                : CGRect(x: offset, y: 0, width: chunk, height: img.height)
            if let sub = img.cropping(to: rect) {
                tiles.append(sub)
            }
            offset += chunk
        }
    }

    /// Assembles a single full-length `CGImage` in CPU memory (CoreGraphics supports >65,000px bitmaps) for single-file PNG/JPEG export.
    public func assembleFullImage() -> CGImage? {
        guard !tiles.isEmpty else { return nil }
        if tiles.count == 1 { return tiles[0] }

        let totalW = totalPixelWidth
        let totalH = totalPixelHeight
        guard totalW > 0 && totalH > 0 else { return nil }

        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: totalW,
            height: totalH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        // Note: CGContext origin is bottom-left!
        if axis == .vertical {
            var currentTopY = totalH
            for tile in tiles {
                currentTopY -= tile.height
                ctx.draw(tile, in: CGRect(x: 0, y: currentTopY, width: tile.width, height: tile.height))
            }
        } else {
            var currentX = 0
            for tile in tiles {
                ctx.draw(tile, in: CGRect(x: currentX, y: 0, width: tile.width, height: tile.height))
                currentX += tile.width
            }
        }
        return ctx.makeImage()
    }

    /// Multi-Page PDF exporter: splits ultra-long scrolling captures at low-variance inter-line whitespace rows
    /// near each A4/Letter page height so text lines are never sliced mid-character.
    public func exportMultiPagePDF(pageAspectHeightOverWidth: Double = 1.4142) throws -> Data {
        guard let full = assembleFullImage() else {
            throw BundleStoreError.imageEncodingFailed
        }
        let isVert = (axis == .vertical)
        let primarySpan = isVert ? full.height : full.width
        let crossSpan = isVert ? full.width : full.height
        let idealPageSpan = max(256, Int(round(Double(crossSpan) * pageAspectHeightOverWidth)))

        let cutOffsets = Self.computeSmartPageBreaks(in: full, vertical: isVert, idealPageSpan: idealPageSpan, totalSpan: primarySpan)

        let pdfData = NSMutableData()
        var defaultBox = CGRect(x: 0, y: 0, width: 595.0, height: 842.0) // A4 points
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let pdfCtx = CGContext(consumer: consumer, mediaBox: &defaultBox, nil) else {
            throw BundleStoreError.imageEncodingFailed
        }

        for i in 0..<(cutOffsets.count - 1) {
            let start = cutOffsets[i]
            let span = cutOffsets[i + 1] - start
            guard span > 0 else { continue }

            let sliceRect = isVert
                ? CGRect(x: 0, y: start, width: full.width, height: span)
                : CGRect(x: start, y: 0, width: span, height: full.height)
            guard let slice = full.cropping(to: sliceRect) else { continue }

            let pageW: CGFloat = isVert ? 595.0 : CGFloat(595.0 * Double(span) / Double(crossSpan))
            let pageH: CGFloat = isVert ? CGFloat(595.0 * Double(span) / Double(crossSpan)) : 595.0
            let pageBox = CGRect(x: 0, y: 0, width: pageW, height: pageH)
            let pageInfo: [CFString: Any] = [kCGPDFContextMediaBox: NSValue(rect: pageBox)]
            pdfCtx.beginPDFPage(pageInfo as CFDictionary)
            pdfCtx.draw(slice, in: pageBox)
            pdfCtx.endPDFPage()
        }
        pdfCtx.closePDF()
        return pdfData as Data
    }

    /// Scans +-12% around each ideal page cut to locate the quietest (lowest pixel-gradient variance) row/column.
    public static func computeSmartPageBreaks(
        in image: CGImage,
        vertical: Bool,
        idealPageSpan: Int,
        totalSpan: Int
    ) -> [Int] {
        guard totalSpan > idealPageSpan else { return [0, totalSpan] }

        let w = image.width
        let h = image.height
        let bpr = w * 4
        var raw = [UInt8](repeating: 0, count: bpr * h)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: &raw,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bpr,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            var cuts = [0]
            var pos = idealPageSpan
            while pos < totalSpan { cuts.append(pos); pos += idealPageSpan }
            cuts.append(totalSpan)
            return cuts
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        func lineVariance(at index: Int) -> Double {
            var diffSum = 0
            if vertical {
                let rowOffset = index * bpr
                let step = max(1, w / 128)
                var prevLuma = Int(raw[rowOffset]) + Int(raw[rowOffset + 1]) * 2 + Int(raw[rowOffset + 2])
                var x = step
                while x < w {
                    let off = rowOffset + x * 4
                    let luma = Int(raw[off]) + Int(raw[off + 1]) * 2 + Int(raw[off + 2])
                    diffSum += abs(luma - prevLuma)
                    prevLuma = luma
                    x += step
                }
            } else {
                let step = max(1, h / 128)
                var prevLuma = Int(raw[index * 4]) + Int(raw[index * 4 + 1]) * 2 + Int(raw[index * 4 + 2])
                var y = step
                while y < h {
                    let off = y * bpr + index * 4
                    let luma = Int(raw[off]) + Int(raw[off + 1]) * 2 + Int(raw[off + 2])
                    diffSum += abs(luma - prevLuma)
                    prevLuma = luma
                    y += step
                }
            }
            return Double(diffSum)
        }

        var breaks: [Int] = [0]
        var cursor = 0
        let searchRadius = max(24, idealPageSpan / 8)

        while cursor + idealPageSpan < totalSpan {
            let target = cursor + idealPageSpan
            let low = max(cursor + idealPageSpan / 2, target - searchRadius)
            let high = min(totalSpan - 32, target + searchRadius)
            var bestCut = target
            var bestScore = Double.greatestFiniteMagnitude
            if low <= high {
                for candidate in low...high {
                    let score = lineVariance(at: candidate)
                    if score < bestScore {
                        bestScore = score
                        bestCut = candidate
                        if score == 0 { break }
                    }
                }
            }
            breaks.append(bestCut)
            cursor = bestCut
        }
        breaks.append(totalSpan)
        return breaks
    }

    private static func concat(_ a: CGImage, _ b: CGImage, axis: Axis) -> CGImage? {
        let outW = (axis == .vertical) ? max(a.width, b.width) : (a.width + b.width)
        let outH = (axis == .vertical) ? (a.height + b.height) : max(a.height, b.height)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        if axis == .vertical {
            ctx.draw(a, in: CGRect(x: 0, y: b.height, width: a.width, height: a.height))
            ctx.draw(b, in: CGRect(x: 0, y: 0, width: b.width, height: b.height))
        } else {
            ctx.draw(a, in: CGRect(x: 0, y: 0, width: a.width, height: a.height))
            ctx.draw(b, in: CGRect(x: a.width, y: 0, width: b.width, height: b.height))
        }
        return ctx.makeImage()
    }
}
