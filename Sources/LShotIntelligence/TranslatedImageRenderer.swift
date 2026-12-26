import Foundation
import AppKit
import CoreGraphics
import LShotCore

public enum TranslatedImageRenderer {
    public static func render(
        base: CGImage,
        paragraphs: [TranslationParagraph]
    ) -> CGImage {
        let width = base.width
        let height = base.height
        guard width > 0, height > 0 else { return base }

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return base
        }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.draw(base, in: bounds)

        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        let previousGraphicsContext = NSGraphicsContext.current
        let flippedNSContext = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.current = flippedNSContext

        for paragraph in paragraphs {
            guard let translated = paragraph.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !translated.isEmpty else {
                continue
            }

            let bg = TranslationColorSampler.backgroundColor(of: base, pixelRect: paragraph.pixelRect)
            let fg = TranslationColorSampler.contrastingTextColor(for: bg)

            let coverRect = paragraph.pixelRect.insetBy(dx: -2, dy: -2).intersection(bounds)
            guard !coverRect.isNull, coverRect.width > 0, coverRect.height > 0 else { continue }

            ctx.saveGState()
            let radius = min(4.0, min(coverRect.width, coverRect.height) * 0.2)
            let bgPath = CGPath(roundedRect: coverRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.addPath(bgPath)
            ctx.setFillColor(bg.cgColor)
            ctx.fillPath()
            ctx.restoreGState()

            let verticalPad = paragraph.lineHeightPx * 0.3
            let drawRect = paragraph.pixelRect.insetBy(dx: -2, dy: -verticalPad).intersection(bounds)
            guard !drawRect.isNull, drawRect.width > 1, drawRect.height > 1 else { continue }

            let minFont = max(9.0, paragraph.lineHeightPx * 0.45)
            let maxFont = max(10.0, paragraph.lineHeightPx * 0.85)
            let fontSize = TranslationLayoutFitter.bestFontSize(
                text: translated,
                boxSize: drawRect.size,
                minSize: minFont,
                maxSize: maxFont
            )

            ctx.saveGState()
            ctx.clip(to: drawRect)

            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byWordWrapping
            style.lineSpacing = max(1.0, fontSize * 0.12)

            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .regular),
                .foregroundColor: fg.nsColor,
                .paragraphStyle: style
            ]
            NSString(string: translated).draw(
                with: drawRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
                attributes: attrs
            )
            ctx.restoreGState()
        }

        NSGraphicsContext.current = previousGraphicsContext
        ctx.restoreGState()

        return ctx.makeImage() ?? base
    }
}
