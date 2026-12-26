import Foundation
import CoreGraphics
import Vision

public enum OCRFormattingMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case smartParagraph
    case keepLineBreaks
    case tableTSV

    public var id: String { rawValue }
}

/// Normalized top-left geometric text block (`x, y, width, height` in `[0, 1]` where `y = 0` is top of image).
public struct RecognizedTextLineBlock: Equatable, Sendable {
    public var text: String
    public var topLeftNormalizedBox: CGRect

    public init(text: String, topLeftNormalizedBox: CGRect) {
        self.text = text
        self.topLeftNormalizedBox = topLeftNormalizedBox
    }
}

public struct OCRRecognitionResult: Equatable, Sendable {
    public var recommendedMode: OCRFormattingMode
    public var smartParagraphText: String
    public var keepLineBreaksText: String
    public var tableTSVText: String
    public var qrPayloads: [String]

    public init(
        recommendedMode: OCRFormattingMode,
        smartParagraphText: String,
        keepLineBreaksText: String,
        tableTSVText: String,
        qrPayloads: [String]
    ) {
        self.recommendedMode = recommendedMode
        self.smartParagraphText = smartParagraphText
        self.keepLineBreaksText = keepLineBreaksText
        self.tableTSVText = tableTSVText
        self.qrPayloads = qrPayloads
    }

    public func text(for mode: OCRFormattingMode) -> String {
        switch mode {
        case .smartParagraph: return smartParagraphText
        case .keepLineBreaks: return keepLineBreaksText
        case .tableTSV: return tableTSVText
        }
    }

    public var isEmpty: Bool {
        keepLineBreaksText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && qrPayloads.isEmpty
    }
}

/// On-device multi-language Apple Vision OCR + QR detector paired with geometric Code / Prose / Table reconstruction (ADR-11).
public enum OCREngine {
    public static func recognizeLines(in image: CGImage) -> [RecognizedTextLineBlock] {
        performVision(in: image, detectBarcodes: false).blocks
    }

    public static func recognize(in image: CGImage) -> OCRRecognitionResult {
        let vision = performVision(in: image, detectBarcodes: true)
        return OCRLayoutReconstructor.reconstruct(blocks: vision.blocks, qrPayloads: vision.qrPayloads)
    }

    private static func performVision(
        in image: CGImage,
        detectBarcodes: Bool
    ) -> (blocks: [RecognizedTextLineBlock], qrPayloads: [String]) {
        let textReq = VNRecognizeTextRequest()
        textReq.recognitionLevel = .accurate
        textReq.automaticallyDetectsLanguage = true
        textReq.usesLanguageCorrection = true

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        var qrStrings: [String] = []
        if detectBarcodes {
            let barcodeReq = VNDetectBarcodesRequest()
            try? handler.perform([textReq, barcodeReq])
            qrStrings = (barcodeReq.results ?? [])
                .compactMap { $0.payloadStringValue }
                .filter { !$0.isEmpty }
        } else {
            try? handler.perform([textReq])
        }

        let blocks: [RecognizedTextLineBlock] = (textReq.results ?? []).compactMap { obs in
            guard let top = obs.topCandidates(1).first else { return nil }
            let b = obs.boundingBox
            let topLeft = CGRect(x: b.minX, y: 1.0 - b.maxY, width: b.width, height: b.height)
            return RecognizedTextLineBlock(text: top.string, topLeftNormalizedBox: topLeft)
        }
        return (blocks, qrStrings)
    }
}

/// Pure geometric layout analyzer classifying & formatting OCR blocks into Smart Paragraphs, Indented Code Lines, and TSV Tables.
public enum OCRLayoutReconstructor {
    public static func reconstruct(
        blocks: [RecognizedTextLineBlock],
        qrPayloads: [String] = []
    ) -> OCRRecognitionResult {
        let valid = blocks.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !valid.isEmpty else {
            return OCRRecognitionResult(
                recommendedMode: .smartParagraph,
                smartParagraphText: "",
                keepLineBreaksText: "",
                tableTSVText: "",
                qrPayloads: qrPayloads
            )
        }

        // 1. Group fragments into visual horizontal rows based on vertical overlap / center proximity
        let heights = valid.map { Double($0.topLeftNormalizedBox.height) }.sorted()
        let medianH = max(0.008, heights[heights.count / 2])

        let sortedByY = valid.sorted { a, b in
            let dy = a.topLeftNormalizedBox.midY - b.topLeftNormalizedBox.midY
            if abs(Double(dy)) > medianH * 0.55 {
                return a.topLeftNormalizedBox.midY < b.topLeftNormalizedBox.midY
            }
            return a.topLeftNormalizedBox.minX < b.topLeftNormalizedBox.minX
        }

        var rows: [[RecognizedTextLineBlock]] = []
        for item in sortedByY {
            if var lastRow = rows.last,
               let anchor = lastRow.first,
               abs(Double(item.topLeftNormalizedBox.midY - anchor.topLeftNormalizedBox.midY)) <= medianH * 0.58 {
                lastRow.append(item)
                lastRow.sort { $0.topLeftNormalizedBox.minX < $1.topLeftNormalizedBox.minX }
                rows[rows.count - 1] = lastRow
            } else {
                rows.append([item])
            }
        }

        let minLeftX = valid.map { Double($0.topLeftNormalizedBox.minX) }.min() ?? 0.0
        let maxRightX = valid.map { Double($0.topLeftNormalizedBox.maxX) }.max() ?? 1.0
        let contentWidth = max(0.1, maxRightX - minLeftX)

        // Estimate approx character width for leading indentation reconstruction
        let charWidths: [Double] = valid.compactMap { b in
            let count = max(b.text.count, 1)
            return Double(b.topLeftNormalizedBox.width) / Double(count)
        }.sorted()
        let medianCharW = max(0.006, charWidths[charWidths.count / 2])

        // 2. Build `keepLineBreaks` (preserving leading spaces for indented code blocks)
        var rawLines: [String] = []
        for row in rows {
            let firstX = Double(row[0].topLeftNormalizedBox.minX)
            let indentSpaces = min(32, max(0, Int(round((firstX - minLeftX) / medianCharW))))
            let joinedRow = row.map(\.text).joined(separator: "  ")
            let prefix = indentSpaces >= 2 ? String(repeating: " ", count: indentSpaces) : ""
            rawLines.append(prefix + joinedRow)
        }
        let keepLineBreaksText = rawLines.joined(separator: "\n")

        // 3. Build `tableTSV` (join multi-cell rows with tabs, aligning column X anchors)
        let tableTSVText = rows.map { row in
            row.map { $0.text.trimmingCharacters(in: .whitespaces) }.joined(separator: "\t")
        }.joined(separator: "\n")

        // 4. Build `smartParagraph` (merge hard wraps inside paragraphs, preserve blank lines between paragraphs)
        var paragraphs: [String] = []
        var currentPara = ""
        for i in 0..<rows.count {
            let row = rows[i]
            let rowText = row.map { $0.text.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
            if currentPara.isEmpty {
                currentPara = rowText
            } else {
                let prevRow = rows[i - 1]
                let prevBottom = Double(prevRow.map(\.topLeftNormalizedBox.maxY).max() ?? 0)
                let currTop = Double(row.map(\.topLeftNormalizedBox.minY).min() ?? 0)
                let vGap = currTop - prevBottom
                let prevRight = Double(prevRow.map(\.topLeftNormalizedBox.maxX).max() ?? 0)
                let prevFillRatio = (prevRight - minLeftX) / contentWidth

                let isNewParagraph = (vGap > medianH * 0.85) || (prevFillRatio < 0.65 && endsWithTerminalPunctuation(currentPara))
                if isNewParagraph {
                    paragraphs.append(currentPara)
                    currentPara = rowText
                } else {
                    currentPara = joinSmartLineWrap(currentPara, rowText)
                }
            }
        }
        if !currentPara.isEmpty {
            paragraphs.append(currentPara)
        }
        let smartParagraphText = paragraphs.joined(separator: "\n\n")

        // 5. Classify recommended default mode: Table vs Code vs Smart Paragraph
        let multiCellRowRatio = Double(rows.filter { $0.count >= 2 }.count) / Double(max(rows.count, 1))
        let recommended: OCRFormattingMode
        if rows.count >= 2 && multiCellRowRatio >= 0.60 {
            recommended = .tableTSV
        } else if looksLikeSourceCode(lines: rawLines) {
            recommended = .keepLineBreaks
        } else {
            recommended = .smartParagraph
        }

        return OCRRecognitionResult(
            recommendedMode: recommended,
            smartParagraphText: smartParagraphText,
            keepLineBreaksText: keepLineBreaksText,
            tableTSVText: tableTSVText,
            qrPayloads: qrPayloads
        )
    }

    private static func joinSmartLineWrap(_ left: String, _ right: String) -> String {
        guard let lastChar = left.last, let firstChar = right.first else {
            return left + right
        }
        // Hyphenated English line-break ("inter-\nnational" -> "international")
        if lastChar == "-" && left.count >= 2 {
            let beforeHyphen = left[left.index(left.endIndex, offsetBy: -2)]
            if beforeHyphen.isASCII && beforeHyphen.isLetter && firstChar.isASCII && firstChar.isLowercase {
                return String(left.dropLast()) + right
            }
        }
        // CJK seamless join (Chinese/Japanese Kana/Kanji do not use spaces between wrapped lines)
        if isCJKCharacter(lastChar) && isCJKCharacter(firstChar) {
            return left + right
        }
        return left + " " + right
    }

    private static func isCJKCharacter(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v) || // CJK Unified Ideographs
               (0x3040...0x30FF).contains(v) || // Hiragana & Katakana
               (0x3000...0x303F).contains(v) || // CJK Punctuation
               (0xFF00...0xFFEF).contains(v)    // Fullwidth Forms
    }

    private static func endsWithTerminalPunctuation(_ s: String) -> Bool {
        guard let last = s.trimmingCharacters(in: .whitespaces).last else { return false }
        return [".", "!", "?", ":", "。", "！", "？", "：", ";", "；"].contains(last)
    }

    private static func looksLikeSourceCode(lines: [String]) -> Bool {
        guard !lines.isEmpty else { return false }
        let codeKeywords = ["func ", "let ", "var ", "const ", "import ", "return ", "class ", "struct ", "def ", "public ", "private ", "if (", "for ("]
        let codeSymbols: Set<Character> = ["{", "}", ";", "=", "(", ")", "[", "]"]

        var indentedCount = 0
        var codeLineHits = 0
        for line in lines {
            if line.hasPrefix("  ") || line.hasPrefix("\t") {
                indentedCount += 1
            }
            let symCount = line.filter { codeSymbols.contains($0) }.count
            let kwHit = codeKeywords.contains { line.contains($0) } || line.contains("->") || line.contains("=>") || line.contains("==")
            if kwHit || symCount >= 2 {
                codeLineHits += 1
            }
        }
        let hitRatio = Double(codeLineHits) / Double(lines.count)
        let indentRatio = Double(indentedCount) / Double(lines.count)
        return hitRatio >= 0.35 || (lines.count >= 3 && indentRatio >= 0.30 && hitRatio >= 0.20)
    }
}
