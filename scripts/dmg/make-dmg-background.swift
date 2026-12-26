import Foundation
import AppKit
import CoreGraphics
import ImageIO

guard CommandLine.arguments.count >= 3 else {
    fputs("Usage: make-dmg-background <outputDir> <adhoc|notarized>\n", stderr)
    exit(1)
}

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let mode = CommandLine.arguments[2].lowercased()
let showFirstLaunchTip = (mode != "notarized")

try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

let widthPt: CGFloat = 660
let heightPt: CGFloat = 400

func renderBackground(scale: CGFloat, to fileURL: URL) -> Bool {
    let pixelW = Int(widthPt * scale)
    let pixelH = Int(heightPt * scale)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!

    guard let ctx = CGContext(
        data: nil,
        width: pixelW,
        height: pixelH,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return false
    }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.setAllowsFontSmoothing(true)
    ctx.setShouldSmoothFonts(true)

    // Flip coordinate system to top-left origin in logical points (660 x 400)
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: 0, y: heightPt)
    ctx.scaleBy(x: 1, y: -1)

    // 1. Soft light vertical gradient (#F6F8FC -> #E7EDF6) so Finder dark icon labels stay crisp
    let bgColors = [
        CGColor(srgbRed: 246.0 / 255.0, green: 248.0 / 255.0, blue: 252.0 / 255.0, alpha: 1.0),
        CGColor(srgbRed: 231.0 / 255.0, green: 237.0 / 255.0, blue: 246.0 / 255.0, alpha: 1.0)
    ] as CFArray
    if let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: 0, y: heightPt),
            options: []
        )
    }

    // Subtle top light sheen for native macOS polish
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.45))
    ctx.fill(CGRect(x: 0, y: 0, width: widthPt, height: 1))

    // 2. Thick rounded directional arrow between LShot.app ({165, 185}) and Applications ({495, 185})
    let arrowCenterY: CGFloat = 185
    let arrowStartX: CGFloat = 258
    let arrowTipX: CGFloat = 402
    let headWingX: CGFloat = 374
    let headWingDeltaY: CGFloat = 26

    let rawArrowPath = CGMutablePath()
    rawArrowPath.move(to: CGPoint(x: arrowStartX, y: arrowCenterY))
    rawArrowPath.addLine(to: CGPoint(x: arrowTipX - 2, y: arrowCenterY))
    rawArrowPath.move(to: CGPoint(x: headWingX, y: arrowCenterY - headWingDeltaY))
    rawArrowPath.addLine(to: CGPoint(x: arrowTipX, y: arrowCenterY))
    rawArrowPath.addLine(to: CGPoint(x: headWingX, y: arrowCenterY + headWingDeltaY))

    let strokedArrow = rawArrowPath.copy(
        strokingWithWidth: 11.5,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 10
    )

    // Soft elevation shadow under the arrow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: 4),
        blur: 10,
        color: CGColor(srgbRed: 0.14, green: 0.34, blue: 0.88, alpha: 0.20)
    )
    ctx.addPath(strokedArrow)
    ctx.setFillColor(CGColor(srgbRed: 0.24, green: 0.44, blue: 0.94, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Gradient fill matching LShot's AppIcon blue -> indigo gradient
    ctx.saveGState()
    ctx.addPath(strokedArrow)
    ctx.clip(using: .winding)
    let arrowColors = [
        CGColor(srgbRed: 0.07, green: 0.52, blue: 0.96, alpha: 1.0),
        CGColor(srgbRed: 0.34, green: 0.20, blue: 0.88, alpha: 1.0)
    ] as CFArray
    if let arrowGrad = CGGradient(colorsSpace: cs, colors: arrowColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            arrowGrad,
            start: CGPoint(x: arrowStartX - 8, y: arrowCenterY),
            end: CGPoint(x: arrowTipX + 8, y: arrowCenterY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }
    ctx.restoreGState()

    // 3. Bilingual Top Title & Optional Bottom Gatekeeper Tip (NSGraphicsContext flipped = true)
    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
    NSGraphicsContext.current = nsCtx

    func drawCenteredText(
        _ text: String,
        y: CGFloat,
        font: NSFont,
        color: NSColor
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let size = attrStr.size()
        let drawRect = CGRect(
            x: 24,
            y: y,
            width: widthPt - 48,
            height: ceil(size.height) + 4
        )
        attrStr.draw(in: drawRect)
    }

    // Top title lines
    let titleColorEN = NSColor(srgbRed: 31.0 / 255.0, green: 36.0 / 255.0, blue: 48.0 / 255.0, alpha: 1.0)
    let titleColorZH = NSColor(srgbRed: 74.0 / 255.0, green: 82.0 / 255.0, blue: 99.0 / 255.0, alpha: 1.0)
    drawCenteredText(
        "Drag LShot to Applications",
        y: 38,
        font: NSFont.systemFont(ofSize: 20, weight: .semibold),
        color: titleColorEN
    )
    drawCenteredText(
        "将 LShot 拖入「应用程序」文件夹完成安装",
        y: 68,
        font: NSFont.systemFont(ofSize: 14, weight: .regular),
        color: titleColorZH
    )

    // Bottom first-launch instructions (ad-hoc / unnotarized builds only)
    if showFirstLaunchTip {
        let tipColor = NSColor(srgbRed: 107.0 / 255.0, green: 115.0 / 255.0, blue: 133.0 / 255.0, alpha: 1.0)
        drawCenteredText(
            "ⓘ First launch blocked? System Settings → Privacy & Security → Open Anyway",
            y: 334,
            font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            color: tipColor
        )
        drawCenteredText(
            "首次打开被拦截？系统设置 → 隐私与安全性 → 仍要打开",
            y: 354,
            font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
            color: tipColor
        )
    }

    NSGraphicsContext.restoreGraphicsState()

    guard let cgImage = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(fileURL as CFURL, "public.png" as CFString, 1, nil) else {
        return false
    }

    let dpi = 72.0 * Double(scale)
    let props: [CFString: Any] = [
        kCGImagePropertyDPIWidth: dpi,
        kCGImagePropertyDPIHeight: dpi
    ]
    CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
    return CGImageDestinationFinalize(dest)
}

let url1x = outputDir.appendingPathComponent("background.png")
let url2x = outputDir.appendingPathComponent("background@2x.png")

guard renderBackground(scale: 1.0, to: url1x),
      renderBackground(scale: 2.0, to: url2x) else {
    fputs("Failed to generate DMG background PNGs.\n", stderr)
    exit(2)
}
