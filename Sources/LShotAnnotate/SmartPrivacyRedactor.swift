import Foundation
import CoreGraphics
import Vision
import LShotCore

public struct DetectedSensitiveItem: Identifiable, Equatable, Sendable {
    public enum Category: String, Codable, Sendable {
        case email
        case phone
        case apiKeyOrSecret
        case ipAddress
        case idOrCardNumber
    }

    public let id: UUID
    public let category: Category
    public let matchedPreview: String
    public let pixelRectTopLeft: CGRect

    public init(id: UUID = UUID(), category: Category, matchedPreview: String, pixelRectTopLeft: CGRect) {
        self.id = id
        self.category = category
        self.matchedPreview = matchedPreview
        self.pixelRectTopLeft = pixelRectTopLeft
    }
}

/// 100% Offline On-Device Apple Vision sensitive information scanner & one-click redactor (ADR-07).
/// Detects emails, CN/international phone numbers, API keys / tokens / JWTs, IPv4 addresses, and ID/bank card numbers.
public enum SmartPrivacyRedactor {
    private static let patterns: [(DetectedSensitiveItem.Category, String)] = [
        // API Keys, Secret Tokens, Bearer JWTs, GitHub/OpenAI/AWS tokens
        (.apiKeyOrSecret, #"(?:sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{24,}|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}|Bearer\s+[A-Za-z0-9._\-]{16,})"#),
        // Email addresses
        (.email, #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,12}"#),
        // Mainland 18-digit ID or 16-19 digit Bank Card
        (.idOrCardNumber, #"\b(?:\d{17}[\dXx]|\d{4}[ -]?\d{4}[ -]?\d{4}[ -]?\d{4}(?:\d{1,3})?)\b"#),
        // Phone numbers (CN 11-digit mobile & international E.164 / dashed)
        (.phone, #"(?:\+?86[- ]?)?1[3-9]\d[- ]?\d{4}[- ]?\d{4}\b|\+\d{1,3}[- ]\d{2,4}[- ]\d{3,4}[- ]\d{3,4}"#),
        // IPv4 addresses (excluding 127.0.0.1 / 0.0.0.0)
        (.ipAddress, #"\b(?!127\.0\.0\.1\b)(?!0\.0\.0\.0\b)(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)\b"#)
    ]

    /// Runs Apple Vision OCR strictly locally on `image` and locates pixel bounding boxes of any sensitive substrings.
    public static func detectSensitiveRegions(in image: CGImage) -> [DetectedSensitiveItem] {
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        guard imgW >= 8 && imgH >= 8 else { return [] }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([request])

        guard let observations = request.results else { return [] }
        var detected: [DetectedSensitiveItem] = []

        for obs in observations {
            guard let topCandidate = obs.topCandidates(1).first else { continue }
            let text = topCandidate.string
            let matches = scanString(text)

            for (cat, range, preview) in matches {
                // Vision boundingBox(for:) uses normalized bottom-left coordinates [0, 1]
                let normRect = (try? topCandidate.boundingBox(for: range)?.boundingBox) ?? obs.boundingBox
                let pxRect = CGRect(
                    x: normRect.minX * imgW - 4,
                    y: (1.0 - normRect.maxY) * imgH - 3,
                    width: normRect.width * imgW + 8,
                    height: normRect.height * imgH + 6
                ).intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))

                if pxRect.width >= 4 && pxRect.height >= 4 {
                    detected.append(DetectedSensitiveItem(
                        category: cat,
                        matchedPreview: preview,
                        pixelRectTopLeft: pxRect
                    ))
                }
            }
        }
        return deduplicateOverlapping(detected)
    }

    /// Pure text matcher exposed for deterministic unit verification in `LShotTestsRunner`.
    public static func scanString(_ text: String) -> [(DetectedSensitiveItem.Category, Range<String.Index>, String)] {
        var hits: [(DetectedSensitiveItem.Category, Range<String.Index>, String)] = []
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)

        for (category, pattern) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: text, range: nsRange) {
                guard let swiftRange = Range(match.range, in: text) else { continue }
                // Skip if already covered by an earlier higher-priority pattern
                if hits.contains(where: { $0.1.overlaps(swiftRange) }) {
                    continue
                }
                let rawToken = String(text[swiftRange])
                hits.append((category, swiftRange, maskPreview(rawToken)))
            }
        }
        return hits
    }

    public static func buildRedactionItems(
        from detected: [DetectedSensitiveItem],
        style: RedactStyle = .pixelate
    ) -> [AnnotationItem] {
        detected.map { item in
            AnnotationItem(payload: .redact(
                rect: item.pixelRectTopLeft,
                style: style,
                intensity: 0.65,
                solidColor: .black
            ))
        }
    }

    private static func maskPreview(_ raw: String) -> String {
        guard raw.count > 6 else { return "***" }
        return "\(raw.prefix(3))•••\(raw.suffix(2))"
    }

    private static func deduplicateOverlapping(_ items: [DetectedSensitiveItem]) -> [DetectedSensitiveItem] {
        var result: [DetectedSensitiveItem] = []
        for item in items {
            let overlaps = result.contains { existing in
                let inter = existing.pixelRectTopLeft.intersection(item.pixelRectTopLeft)
                guard !inter.isNull else { return false }
                let minArea = min(
                    existing.pixelRectTopLeft.width * existing.pixelRectTopLeft.height,
                    item.pixelRectTopLeft.width * item.pixelRectTopLeft.height
                )
                return (inter.width * inter.height) > minArea * 0.65
            }
            if !overlaps {
                result.append(item)
            }
        }
        return result
    }
}
