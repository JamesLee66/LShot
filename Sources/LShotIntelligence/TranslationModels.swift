import Foundation
import AppKit
import CoreGraphics
import NaturalLanguage
import LShotCore

public enum TranslationEngineKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case appleOffline
    case deepL
    case google
    case baidu
    case tencent
    case openAICompatible

    public var id: String { rawValue }

    public var titleKey: L10nKey {
        switch self {
        case .appleOffline: return .translateEngineApple
        case .deepL: return .translateEngineDeepL
        case .google: return .translateEngineGoogle
        case .baidu: return .translateEngineBaidu
        case .tencent: return .translateEngineTencent
        case .openAICompatible: return .translateEngineOpenAI
        }
    }

    public var isOnline: Bool {
        self != .appleOffline
    }
}

public enum TranslationLanguageMapper {
    public static func deepL(_ language: SupportedLanguage) -> String {
        switch language {
        case .en: return "EN-US"
        case .zhHans: return "ZH-HANS"
        case .zhHant: return "ZH-HANT"
        case .ja: return "JA"
        case .ko: return "KO"
        case .es: return "ES"
        case .fr: return "FR"
        case .de: return "DE"
        case .pt: return "PT-BR"
        case .ru: return "RU"
        case .it: return "IT"
        case .tr: return "TR"
        }
    }

    public static func google(_ language: SupportedLanguage) -> String {
        switch language {
        case .en: return "en"
        case .zhHans: return "zh-CN"
        case .zhHant: return "zh-TW"
        case .ja: return "ja"
        case .ko: return "ko"
        case .es: return "es"
        case .fr: return "fr"
        case .de: return "de"
        case .pt: return "pt"
        case .ru: return "ru"
        case .it: return "it"
        case .tr: return "tr"
        }
    }

    public static func baidu(_ language: SupportedLanguage) -> String {
        switch language {
        case .en: return "en"
        case .zhHans: return "zh"
        case .zhHant: return "cht"
        case .ja: return "jp"
        case .ko: return "kor"
        case .es: return "spa"
        case .fr: return "fra"
        case .de: return "de"
        case .pt: return "pt"
        case .ru: return "ru"
        case .it: return "it"
        case .tr: return "tr"
        }
    }

    public static func tencent(_ language: SupportedLanguage) -> String {
        switch language {
        case .en: return "en"
        case .zhHans: return "zh"
        case .zhHant: return "zh-TW"
        case .ja: return "ja"
        case .ko: return "ko"
        case .es: return "es"
        case .fr: return "fr"
        case .de: return "de"
        case .pt: return "pt"
        case .ru: return "ru"
        case .it: return "it"
        case .tr: return "tr"
        }
    }

    public static func apple(_ language: SupportedLanguage) -> Locale.Language {
        Locale.Language(identifier: language.rawValue)
    }

    public static func englishName(_ language: SupportedLanguage) -> String {
        switch language {
        case .en: return "English"
        case .zhHans: return "Simplified Chinese"
        case .zhHant: return "Traditional Chinese"
        case .ja: return "Japanese"
        case .ko: return "Korean"
        case .es: return "Spanish"
        case .fr: return "French"
        case .de: return "German"
        case .pt: return "Portuguese"
        case .ru: return "Russian"
        case .it: return "Italian"
        case .tr: return "Turkish"
        }
    }
}

public enum TranslationSourceDetector {
    public static func detect(_ text: String) -> SupportedLanguage? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        guard let dominant = recognizer.dominantLanguage else { return nil }
        switch dominant {
        case .simplifiedChinese: return .zhHans
        case .traditionalChinese: return .zhHant
        case .english: return .en
        case .japanese: return .ja
        case .korean: return .ko
        case .spanish: return .es
        case .french: return .fr
        case .german: return .de
        case .portuguese: return .pt
        case .russian: return .ru
        case .italian: return .it
        case .turkish: return .tr
        default:
            return SupportedLanguage.resolveIdentifier(dominant.rawValue)
        }
    }
}

public enum TranslationTargetResolver {
    public static func resolve(
        preferred: SupportedLanguage?,
        uiLanguage: SupportedLanguage,
        detectedSource: SupportedLanguage?
    ) -> SupportedLanguage {
        let base = preferred ?? uiLanguage
        if let detected = detectedSource, detected == base {
            return base == .en ? .zhHans : .en
        }
        return base
    }
}

public struct TranslationParagraph: Identifiable, Equatable, Sendable {
    public let id: Int
    public var sourceText: String
    public var pixelRect: CGRect
    public var lineHeightPx: CGFloat
    public var translatedText: String?

    public init(
        id: Int,
        sourceText: String,
        pixelRect: CGRect,
        lineHeightPx: CGFloat,
        translatedText: String? = nil
    ) {
        self.id = id
        self.sourceText = sourceText
        self.pixelRect = pixelRect
        self.lineHeightPx = lineHeightPx
        self.translatedText = translatedText
    }
}

public enum TranslationParagraphGrouper {
    private struct Cluster {
        var text: String
        var rect: CGRect
        var lastLineRect: CGRect
        var totalLineHeight: CGFloat
        var lineCount: Int

        var avgLineHeight: CGFloat {
            totalLineHeight / CGFloat(max(lineCount, 1))
        }
    }

    public static func group(
        lines: [RecognizedTextLineBlock],
        imagePixelSize: CGSize
    ) -> [TranslationParagraph] {
        guard imagePixelSize.width > 0, imagePixelSize.height > 0 else { return [] }

        struct PixelLine {
            let text: String
            let rect: CGRect
        }

        let imgW = imagePixelSize.width
        let imgH = imagePixelSize.height

        let cleaned: [PixelLine] = lines.compactMap { block in
            let sanitized = block.text
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sanitized.isEmpty else { return nil }
            let b = block.topLeftNormalizedBox
            let rx = max(0, b.minX * imgW)
            let ry = max(0, b.minY * imgH)
            let rw = max(1, b.width * imgW)
            let rh = max(1, b.height * imgH)
            return PixelLine(text: sanitized, rect: CGRect(x: rx, y: ry, width: rw, height: rh))
        }

        guard !cleaned.isEmpty else { return [] }

        let sorted = cleaned.sorted { a, b in
            let tol = min(a.rect.height, b.rect.height) * 0.35
            if abs(a.rect.minY - b.rect.minY) > tol {
                return a.rect.minY < b.rect.minY
            }
            return a.rect.minX < b.rect.minX
        }

        var clusters: [Cluster] = []
        for line in sorted {
            var bestIndex: Int?
            var bestGap = CGFloat.greatestFiniteMagnitude

            for idx in clusters.indices {
                let cluster = clusters[idx]
                let avgH = max(1, cluster.avgLineHeight)
                let heightRatio = line.rect.height / avgH
                guard heightRatio >= 0.7 && heightRatio <= 1.4 else { continue }

                let vGap = line.rect.minY - cluster.lastLineRect.maxY
                guard vGap >= -0.45 * avgH && vGap < 0.8 * avgH else { continue }

                let overlapLeft = max(line.rect.minX, cluster.rect.minX)
                let overlapRight = min(line.rect.maxX, cluster.rect.maxX)
                let overlapW = max(0, overlapRight - overlapLeft)
                let narrowerW = max(1, min(line.rect.width, cluster.rect.width))
                guard (overlapW / narrowerW) >= 0.30 else { continue }

                let absGap = abs(vGap)
                if absGap < bestGap {
                    bestGap = absGap
                    bestIndex = idx
                }
            }

            if let idx = bestIndex {
                var c = clusters[idx]
                c.text = joinText(c.text, line.text)
                c.rect = c.rect.union(line.rect)
                c.lastLineRect = line.rect
                c.totalLineHeight += line.rect.height
                c.lineCount += 1
                clusters[idx] = c
            } else {
                clusters.append(
                    Cluster(
                        text: line.text,
                        rect: line.rect,
                        lastLineRect: line.rect,
                        totalLineHeight: line.rect.height,
                        lineCount: 1
                    )
                )
            }
        }

        let ordered = clusters.sorted { a, b in
            let tol = min(a.avgLineHeight, b.avgLineHeight) * 0.5
            if abs(a.rect.minY - b.rect.minY) > tol {
                return a.rect.minY < b.rect.minY
            }
            return a.rect.minX < b.rect.minX
        }

        var result: [TranslationParagraph] = []
        var nextID = 0
        for c in ordered {
            let trimmed = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            result.append(
                TranslationParagraph(
                    id: nextID,
                    sourceText: trimmed,
                    pixelRect: c.rect,
                    lineHeightPx: c.avgLineHeight,
                    translatedText: nil
                )
            )
            nextID += 1
        }
        return result
    }

    private static func joinText(_ left: String, _ right: String) -> String {
        guard let lastChar = left.last, let firstChar = right.first else {
            return left + right
        }
        if isCJKSeamless(lastChar) && isCJKSeamless(firstChar) {
            return left + right
        }
        return left + " " + right
    }

    private static func isCJKSeamless(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v) ||
               (0x3400...0x4DBF).contains(v) ||
               (0x3040...0x30FF).contains(v) ||
               (0x3000...0x303F).contains(v) ||
               (0xFF00...0xFFEF).contains(v)
    }
}

public enum TranslationLayoutFitter {
    public static func bestFontSize(
        text: String,
        boxSize: CGSize,
        minSize: CGFloat,
        maxSize: CGFloat
    ) -> CGFloat {
        let lowBound = min(minSize, maxSize)
        let highBound = max(minSize, maxSize)
        guard !text.isEmpty, boxSize.width > 1, boxSize.height > 1 else {
            return lowBound
        }

        var lo = lowBound
        var hi = highBound
        let nsText = NSString(string: text)
        let measureBox = CGSize(width: boxSize.width, height: CGFloat.greatestFiniteMagnitude)

        for _ in 0..<12 {
            let mid = (lo + hi) * 0.5
            let font = NSFont.systemFont(ofSize: mid, weight: .regular)
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byWordWrapping
            style.lineSpacing = max(1.0, mid * 0.12)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .paragraphStyle: style
            ]
            let measured = nsText.boundingRect(
                with: measureBox,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs
            )
            if measured.height <= boxSize.height && measured.width <= boxSize.width + 0.5 {
                lo = mid
            } else {
                hi = mid
            }
        }
        return lo
    }
}

public enum TranslationColorSampler {
    public static func backgroundColor(of image: CGImage, pixelRect: CGRect) -> RGBAColor {
        let imgW = image.width
        let imgH = image.height
        guard imgW > 0, imgH > 0 else { return .white }

        let imgBounds = CGRect(x: 0, y: 0, width: imgW, height: imgH)
        let expanded = pixelRect.insetBy(dx: -4, dy: -4).integral.intersection(imgBounds)
        guard expanded.width >= 1, expanded.height >= 1,
              let cropped = image.cropping(to: expanded) else {
            return .white
        }

        let cw = cropped.width
        let ch = cropped.height
        let bytesPerRow = cw * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * ch)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &buffer,
                width: cw,
                height: ch,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return .white
        }

        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: cw, height: ch))

        let localRect = pixelRect.offsetBy(dx: -expanded.minX, dy: -expanded.minY)
        let minX = Int(floor(localRect.minX))
        let maxX = Int(ceil(localRect.maxX))
        let minY = Int(floor(localRect.minY))
        let maxY = Int(ceil(localRect.maxY))

        var coords: [(Int, Int)] = []
        let perimeterEstimate = max(1, 2 * (max(1, maxX - minX + 4) + max(1, maxY - minY + 4)) * 2)
        let step = max(1, perimeterEstimate / 360)

        let clampX: (Int) -> Int = { min(max($0, 0), cw - 1) }
        let clampY: (Int) -> Int = { min(max($0, 0), ch - 1) }

        // Top & bottom 2px outer bands
        for dy in [minY - 2, minY - 1, maxY, maxY + 1] {
            let y = clampY(dy)
            var x = minX - 2
            while x <= maxX + 1 {
                coords.append((clampX(x), y))
                x += step
            }
        }
        // Left & right 2px outer bands
        for dx in [minX - 2, minX - 1, maxX, maxX + 1] {
            let x = clampX(dx)
            var y = minY
            while y < maxY {
                coords.append((x, clampY(y)))
                y += step
            }
        }

        if coords.count > 400 {
            let strideVal = max(1, coords.count / 400)
            coords = stride(from: 0, to: coords.count, by: strideVal).map { coords[$0] }
        }
        guard !coords.isEmpty else { return .white }

        var rs: [Double] = []
        var gs: [Double] = []
        var bs: [Double] = []
        rs.reserveCapacity(coords.count)
        gs.reserveCapacity(coords.count)
        bs.reserveCapacity(coords.count)

        for (x, y) in coords {
            let offset = y * bytesPerRow + x * 4
            let a = Double(buffer[offset + 3]) / 255.0
            if a <= 0.01 { continue }
            let invA = min(1.0 / a, 255.0)
            let r = min(1.0, (Double(buffer[offset]) / 255.0) * invA)
            let g = min(1.0, (Double(buffer[offset + 1]) / 255.0) * invA)
            let b = min(1.0, (Double(buffer[offset + 2]) / 255.0) * invA)
            rs.append(r)
            gs.append(g)
            bs.append(b)
        }

        guard !rs.isEmpty else { return .white }
        rs.sort()
        gs.sort()
        bs.sort()
        let mid = rs.count / 2
        return RGBAColor(r: rs[mid], g: gs[mid], b: bs[mid], a: 1.0)
    }

    public static func contrastingTextColor(for background: RGBAColor) -> RGBAColor {
        let luminance = 0.2126 * background.r + 0.7152 * background.g + 0.0722 * background.b
        if luminance > 0.55 {
            return RGBAColor(r: 0.08, g: 0.09, b: 0.11, a: 1.0)
        }
        return .white
    }
}
