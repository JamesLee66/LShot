import Foundation
import CoreGraphics

/// High-definition pure-Swift GIF89a encoder (ADR-09).
/// Implements adaptive 255-color Median-Cut palette quantization (reserving index 255 for inter-frame transparency),
/// RGB565 lookup acceleration, bounded Floyd-Steinberg error diffusion dithering, dirty bounding-box cropping,
/// and variable-length LZW GIF89a bitstream writing.
public enum LShotGIFEncoder {
    public struct Frame {
        public var image: CGImage
        public var delaySeconds: Double

        public init(image: CGImage, delaySeconds: Double) {
            self.image = image
            self.delaySeconds = max(delaySeconds, 0.02)
        }
    }

    public enum GIFError: Error {
        case emptyFrames
        case invalidDimensions
    }

    public static func encode(
        frames: [Frame],
        loopCount: Int = 0,
        maxDimension: Int? = nil,
        enableDithering: Bool = true
    ) throws -> Data {
        guard let first = frames.first else { throw GIFError.emptyFrames }

        let scale: Double
        if let maxDim = maxDimension, max(first.image.width, first.image.height) > maxDim {
            scale = Double(maxDim) / Double(max(first.image.width, first.image.height))
        } else {
            scale = 1.0
        }
        let width = max(1, Int(round(Double(first.image.width) * scale)))
        let height = max(1, Int(round(Double(first.image.height) * scale)))
        guard width <= 65535 && height <= 65535 else { throw GIFError.invalidDimensions }

        // Extract sRGB RGBA buffers for all frames
        let rgbaFrames: [[UInt8]] = frames.map { extractRGBA($0.image, width: width, height: height) }

        // Build global adaptive 255-color palette sampled across frames (+ slot 255 reserved for transparency)
        let palette = MedianCutQuantizer.quantize255(from: rgbaFrames, pixelCount: width * height)
        let lut = PaletteLUT(palette: palette)

        var out = Data()
        out.reserveCapacity(width * height + 4096)

        // 1. GIF89a Header
        out.append(contentsOf: Array("GIF89a".utf8))

        // 2. Logical Screen Descriptor (Global Color Table 256 entries -> size flag 7)
        appendUInt16LE(UInt16(width), to: &out)
        appendUInt16LE(UInt16(height), to: &out)
        let packedScreen: UInt8 = 0x80 | (0x07 << 4) | 0x07 // GCT=1, ColorRes=8bit, Sort=0, Size=2^(7+1)=256
        out.append(packedScreen)
        out.append(255) // Background color index
        out.append(0)   // Pixel aspect ratio

        // 3. Global Color Table (256 * 3 bytes)
        for i in 0..<255 {
            let c = palette[i]
            out.append(c.0)
            out.append(c.1)
            out.append(c.2)
        }
        // Index 255: transparent placeholder
        out.append(contentsOf: [0, 0, 0])

        // 4. NETSCAPE2.0 Looping Application Extension
        out.append(contentsOf: [0x21, 0xFF, 0x0B])
        out.append(contentsOf: Array("NETSCAPE2.0".utf8))
        out.append(contentsOf: [0x03, 0x01])
        appendUInt16LE(UInt16(clamping: loopCount), to: &out)
        out.append(0x00)

        // 5. Encode each frame with inter-frame delta bounding-box & transparency optimization
        var previousRGBA: [UInt8]? = nil

        for (index, rgba) in rgbaFrames.enumerated() {
            let delayCs = UInt16(max(2, min(65535, Int(round(frames[index].delaySeconds * 100.0)))))

            let crop = computeDirtyRegion(current: rgba, previous: previousRGBA, width: width, height: height)
            let indexedSubframe = quantizeSubframe(
                current: rgba,
                previous: previousRGBA,
                fullWidth: width,
                crop: crop,
                palette: palette,
                lut: lut,
                dither: enableDithering
            )

            // Graphic Control Extension
            out.append(contentsOf: [0x21, 0xF9, 0x04])
            // Disposal method 1 (Do Not Dispose) + Transparent Color Flag = 1
            out.append(0x04 | 0x01)
            appendUInt16LE(delayCs, to: &out)
            out.append(255) // Transparent color index
            out.append(0x00)

            // Image Descriptor
            out.append(0x2C)
            appendUInt16LE(UInt16(crop.x), to: &out)
            appendUInt16LE(UInt16(crop.y), to: &out)
            appendUInt16LE(UInt16(crop.w), to: &out)
            appendUInt16LE(UInt16(crop.h), to: &out)
            out.append(0x00) // Use Global Color Table

            // LZW Image Data (minimum code size = 8)
            LZWCompressor.writeGIFImageData(indices: indexedSubframe, minCodeSize: 8, to: &out)

            previousRGBA = rgba
        }

        // 6. GIF Trailer
        out.append(0x3B)
        return out
    }

    // MARK: - Frame Extraction & Delta Analysis

    private struct CropBox {
        var x: Int
        var y: Int
        var w: Int
        var h: Int
    }

    private static func extractRGBA(_ image: CGImage, width: Int, height: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: width * height * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        if let ctx = CGContext(
            data: &buf,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return buf
    }

    private static func computeDirtyRegion(current: [UInt8], previous: [UInt8]?, width: Int, height: Int) -> CropBox {
        guard let prev = previous else {
            return CropBox(x: 0, y: 0, w: width, h: height)
        }
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let rowBase = y * width * 4
            for x in 0..<width {
                let off = rowBase + x * 4
                if !pixelsClose(current, prev, offset: off) {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        if maxX < minX || maxY < minY {
            // Identical frame: emit 1x1 transparent pixel
            return CropBox(x: 0, y: 0, w: 1, h: 1)
        }
        return CropBox(x: minX, y: minY, w: maxX - minX + 1, h: maxY - minY + 1)
    }

    @inline(__always)
    private static func pixelsClose(_ a: [UInt8], _ b: [UInt8], offset: Int) -> Bool {
        let dr = abs(Int(a[offset]) - Int(b[offset]))
        let dg = abs(Int(a[offset + 1]) - Int(b[offset + 1]))
        let db = abs(Int(a[offset + 2]) - Int(b[offset + 2]))
        return (dr <= 2 && dg <= 2 && db <= 2)
    }

    private static func quantizeSubframe(
        current: [UInt8],
        previous: [UInt8]?,
        fullWidth: Int,
        crop: CropBox,
        palette: [(UInt8, UInt8, UInt8)],
        lut: PaletteLUT,
        dither: Bool
    ) -> [UInt8] {
        let cw = crop.w
        let ch = crop.h
        var indices = [UInt8](repeating: 255, count: cw * ch)

        var errCurrR = [Int](repeating: 0, count: cw + 2)
        var errCurrG = [Int](repeating: 0, count: cw + 2)
        var errCurrB = [Int](repeating: 0, count: cw + 2)
        var errNextR = [Int](repeating: 0, count: cw + 2)
        var errNextG = [Int](repeating: 0, count: cw + 2)
        var errNextB = [Int](repeating: 0, count: cw + 2)

        for sy in 0..<ch {
            let fy = crop.y + sy
            for sx in 0..<cw {
                let fx = crop.x + sx
                let off = (fy * fullWidth + fx) * 4

                if let prev = previous, pixelsClose(current, prev, offset: off) {
                    indices[sy * cw + sx] = 255 // Transparent delta
                    continue
                }

                // Clamp error diffusion to +-20 levels so crisp UI backgrounds never develop noisy drift
                let er = dither ? min(max(errCurrR[sx + 1] >> 4, -20), 20) : 0
                let eg = dither ? min(max(errCurrG[sx + 1] >> 4, -20), 20) : 0
                let eb = dither ? min(max(errCurrB[sx + 1] >> 4, -20), 20) : 0

                let r = min(max(Int(current[off]) + er, 0), 255)
                let g = min(max(Int(current[off + 1]) + eg, 0), 255)
                let b = min(max(Int(current[off + 2]) + eb, 0), 255)

                let idx = lut.nearestIndex(r: UInt8(r), g: UInt8(g), b: UInt8(b))
                indices[sy * cw + sx] = idx

                if dither {
                    let chosen = palette[Int(idx)]
                    let dr = r - Int(chosen.0)
                    let dg = g - Int(chosen.1)
                    let db = b - Int(chosen.2)

                    errCurrR[sx + 2] += dr * 7
                    errCurrG[sx + 2] += dg * 7
                    errCurrB[sx + 2] += db * 7

                    errNextR[sx] += dr * 3
                    errNextG[sx] += dg * 3
                    errNextB[sx] += db * 3

                    errNextR[sx + 1] += dr * 5
                    errNextG[sx + 1] += dg * 5
                    errNextB[sx + 1] += db * 5

                    errNextR[sx + 2] += dr * 1
                    errNextG[sx + 2] += dg * 1
                    errNextB[sx + 2] += db * 1
                }
            }
            if dither {
                errCurrR = errNextR; errCurrG = errNextG; errCurrB = errNextB
                for i in 0..<(cw + 2) {
                    errNextR[i] = 0; errNextG[i] = 0; errNextB[i] = 0
                }
            }
        }
        return indices
    }

    private static func appendUInt16LE(_ val: UInt16, to data: inout Data) {
        data.append(UInt8(val & 0xFF))
        data.append(UInt8((val >> 8) & 0xFF))
    }
}

// MARK: - Median-Cut 255-Color Quantizer & RGB565 Lookup Table

private enum MedianCutQuantizer {
    struct ColorBox {
        var colors: [SIMD3<Int>]
        var rMin = 255, rMax = 0
        var gMin = 255, gMax = 0
        var bMin = 255, bMax = 0

        init(colors: [SIMD3<Int>]) {
            self.colors = colors
            recomputeBounds()
        }

        mutating func recomputeBounds() {
            rMin = 255; rMax = 0; gMin = 255; gMax = 0; bMin = 255; bMax = 0
            for c in colors {
                if c.x < rMin { rMin = c.x }; if c.x > rMax { rMax = c.x }
                if c.y < gMin { gMin = c.y }; if c.y > gMax { gMax = c.y }
                if c.z < bMin { bMin = c.z }; if c.z > bMax { bMax = c.z }
            }
        }

        var largestSpan: Int {
            max(rMax - rMin, max(gMax - gMin, bMax - bMin))
        }

        func averageColor() -> (UInt8, UInt8, UInt8) {
            guard !colors.isEmpty else { return (0, 0, 0) }
            var rs = 0, gs = 0, bs = 0
            for c in colors { rs += c.x; gs += c.y; bs += c.z }
            let n = colors.count
            return (UInt8(rs / n), UInt8(gs / n), UInt8(bs / n))
        }
    }

    static func quantize255(from frames: [[UInt8]], pixelCount: Int) -> [(UInt8, UInt8, UInt8)] {
        let totalPixels = frames.count * max(pixelCount, 1)
        let strideStep = max(1, totalPixels / 24_000)
        var samples: [SIMD3<Int>] = []
        samples.reserveCapacity(25_000)

        var globalIdx = 0
        for frame in frames {
            let count = frame.count / 4
            var p = globalIdx % strideStep
            while p < count {
                let off = p * 4
                samples.append(SIMD3<Int>(Int(frame[off]), Int(frame[off + 1]), Int(frame[off + 2])))
                p += strideStep
            }
            globalIdx += count
        }

        if samples.isEmpty {
            samples = [SIMD3<Int>(0, 0, 0), SIMD3<Int>(255, 255, 255)]
        }

        var boxes: [ColorBox] = [ColorBox(colors: samples)]
        while boxes.count < 255 {
            guard let splitIdx = boxes.enumerated()
                .filter({ $0.element.colors.count > 1 && $0.element.largestSpan > 0 })
                .max(by: { $0.element.largestSpan * $0.element.colors.count < $1.element.largestSpan * $1.element.colors.count })?
                .offset else {
                break
            }

            var target = boxes.remove(at: splitIdx)
            let rSpan = target.rMax - target.rMin
            let gSpan = target.gMax - target.gMin
            let bSpan = target.bMax - target.bMin

            if gSpan >= rSpan && gSpan >= bSpan {
                target.colors.sort { $0.y < $1.y }
            } else if rSpan >= gSpan && rSpan >= bSpan {
                target.colors.sort { $0.x < $1.x }
            } else {
                target.colors.sort { $0.z < $1.z }
            }

            let mid = target.colors.count / 2
            let left = Array(target.colors[0..<mid])
            let right = Array(target.colors[mid..<target.colors.count])
            boxes.append(ColorBox(colors: left))
            boxes.append(ColorBox(colors: right))
        }

        var palette = boxes.map { $0.averageColor() }
        while palette.count < 255 {
            let v = UInt8((palette.count * 255) / 254)
            palette.append((v, v, v))
        }
        return Array(palette.prefix(255))
    }
}

private final class PaletteLUT {
    private let palette: [(UInt8, UInt8, UInt8)]
    private var cache = [Int16](repeating: -1, count: 65536) // RGB565

    init(palette: [(UInt8, UInt8, UInt8)]) {
        self.palette = palette
    }

    func nearestIndex(r: UInt8, g: UInt8, b: UInt8) -> UInt8 {
        let key = (Int(r >> 3) << 11) | (Int(g >> 2) << 5) | Int(b >> 3)
        let cached = cache[key]
        if cached >= 0 {
            return UInt8(cached)
        }
        var bestIdx = 0
        var bestDist = Int.max
        let ri = Int(r), gi = Int(g), bi = Int(b)
        for i in 0..<palette.count {
            let c = palette[i]
            let dr = ri - Int(c.0)
            let dg = gi - Int(c.1)
            let db = bi - Int(c.2)
            // Perceptual RGB weights
            let dist = dr * dr * 3 + dg * dg * 4 + db * db * 2
            if dist < bestDist {
                bestDist = dist
                bestIdx = i
                if dist == 0 { break }
            }
        }
        cache[key] = Int16(bestIdx)
        return UInt8(bestIdx)
    }
}

// MARK: - GIF89a Variable-Length LZW Bitstream Compressor

private enum LZWCompressor {
    static func writeGIFImageData(indices: [UInt8], minCodeSize: UInt8, to output: inout Data) {
        output.append(minCodeSize)

        let clearCode = 1 << Int(minCodeSize)
        let endCode = clearCode + 1
        var nextCode = endCode + 1
        var codeSize = Int(minCodeSize) + 1

        // Direct open-addressed table: (prefixCode << 8 | suffixByte) -> code
        var table = [Int32](repeating: -1, count: 4096 * 256)
        func resetTable() {
            table.withUnsafeMutableBufferPointer { buf in
                buf.initialize(repeating: -1)
            }
            nextCode = endCode + 1
            codeSize = Int(minCodeSize) + 1
        }

        var subBlock = [UInt8]()
        subBlock.reserveCapacity(255)
        var bitBuffer: UInt32 = 0
        var bitCount = 0

        func emitCode(_ code: Int) {
            bitBuffer |= (UInt32(code) << bitCount)
            bitCount += codeSize
            while bitCount >= 8 {
                subBlock.append(UInt8(bitBuffer & 0xFF))
                bitBuffer >>= 8
                bitCount -= 8
                if subBlock.count == 255 {
                    output.append(255)
                    output.append(contentsOf: subBlock)
                    subBlock.removeAll(keepingCapacity: true)
                }
            }
        }

        emitCode(clearCode)
        if !indices.isEmpty {
            var prefix = Int(indices[0])
            for i in 1..<indices.count {
                let k = Int(indices[i])
                let lookupKey = (prefix << 8) | k
                let hit = Int(table[lookupKey])
                if hit >= 0 {
                    prefix = hit
                } else {
                    emitCode(prefix)
                    if nextCode < 4096 {
                        table[lookupKey] = Int32(nextCode)
                        nextCode += 1
                        if nextCode > (1 << codeSize) && codeSize < 12 {
                            codeSize += 1
                        }
                    } else {
                        emitCode(clearCode)
                        resetTable()
                    }
                    prefix = k
                }
            }
            emitCode(prefix)
        }
        emitCode(endCode)

        if bitCount > 0 {
            subBlock.append(UInt8(bitBuffer & 0xFF))
        }
        if !subBlock.isEmpty {
            output.append(UInt8(subBlock.count))
            output.append(contentsOf: subBlock)
        }
        output.append(0x00) // Block terminator
    }
}
