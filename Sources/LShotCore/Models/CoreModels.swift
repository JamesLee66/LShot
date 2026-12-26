import Foundation
import CoreGraphics
import AppKit

// MARK: - Color & Geometry Primitives

public struct RGBAColor: Codable, Equatable, Hashable, Sendable {
    public var r: Double
    public var g: Double
    public var b: Double
    public var a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = min(max(r, 0), 1)
        self.g = min(max(g, 0), 1)
        self.b = min(max(b, 0), 1)
        self.a = min(max(a, 0), 1)
    }

    public init(nsColor: NSColor) {
        let converted = nsColor.usingColorSpace(.sRGB) ?? nsColor
        self.init(
            r: Double(converted.redComponent),
            g: Double(converted.greenComponent),
            b: Double(converted.blueComponent),
            a: Double(converted.alphaComponent)
        )
    }

    public init?(hex: String) {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6 || cleaned.count == 8,
              let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        if cleaned.count == 6 {
            self.init(
                r: Double((value >> 16) & 0xFF) / 255.0,
                g: Double((value >> 8) & 0xFF) / 255.0,
                b: Double(value & 0xFF) / 255.0,
                a: 1.0
            )
        } else {
            self.init(
                r: Double((value >> 24) & 0xFF) / 255.0,
                g: Double((value >> 16) & 0xFF) / 255.0,
                b: Double((value >> 8) & 0xFF) / 255.0,
                a: Double(value & 0xFF) / 255.0
            )
        }
    }

    public var nsColor: NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    public var cgColor: CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    public var hexString: String {
        let ri = Int(round(r * 255))
        let gi = Int(round(g * 255))
        let bi = Int(round(b * 255))
        if a >= 0.999 {
            return String(format: "#%02X%02X%02X", ri, gi, bi)
        } else {
            let ai = Int(round(a * 255))
            return String(format: "#%02X%02X%02X%02X", ri, gi, bi, ai)
        }
    }

    public static let red = RGBAColor(r: 1.0, g: 0.23, b: 0.19)
    public static let orange = RGBAColor(r: 1.0, g: 0.58, b: 0.0)
    public static let yellow = RGBAColor(r: 1.0, g: 0.84, b: 0.04)
    public static let green = RGBAColor(r: 0.19, g: 0.82, b: 0.35)
    public static let cyan = RGBAColor(r: 0.20, g: 0.78, b: 0.95)
    public static let blue = RGBAColor(r: 0.04, g: 0.52, b: 1.0)
    public static let purple = RGBAColor(r: 0.69, g: 0.32, b: 0.87)
    public static let white = RGBAColor(r: 1.0, g: 1.0, b: 1.0)
    public static let black = RGBAColor(r: 0.08, g: 0.09, b: 0.11)
}

public struct EdgeInsetsModel: Codable, Equatable, Sendable {
    public var top: Double
    public var leading: Double
    public var bottom: Double
    public var trailing: Double

    public init(top: Double = 0, leading: Double = 0, bottom: Double = 0, trailing: Double = 0) {
        self.top = top
        self.leading = leading
        self.bottom = bottom
        self.trailing = trailing
    }

    public static let zero = EdgeInsetsModel()
}

// MARK: - Capture & Export Enums

public enum CaptureKind: String, Codable, CaseIterable, Sendable {
    case area
    case window
    case fullscreen
    case scrolling
    case recording
    case gif

    public var isVideoOrGIF: Bool {
        self == .recording || self == .gif
    }
}

public enum ExportImageFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case png
    case jpeg
    case webp
    case heic
    case pdf

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        case .webp: return "webp"
        case .heic: return "heic"
        case .pdf: return "pdf"
        }
    }

    public var displayName: String {
        rawValue.uppercased()
    }
}

// MARK: - Background Tool & Brand Presets

public enum WindowBackdropMode: String, Codable, CaseIterable, Sendable {
    case originalDesktop
    case transparent
    case styled
}

public enum GradientPresetID: String, Codable, CaseIterable, Identifiable, Sendable {
    case oceanBreeze
    case warmSunset
    case emeraldMist
    case studioSlate
    case auroraViolet
    case crimsonGlow
    case nordicIce
    case amberSand
    case cyberNeon
    case sakuraBloom
    case deepSpace
    case mintCloud
    case royalGold
    case obsidianGlass
    case coralReef
    case midnightIndigo

    public var id: String { rawValue }

    public var gradientStops: [RGBAColor] {
        switch self {
        case .oceanBreeze:
            return [RGBAColor(r: 0.08, g: 0.53, b: 0.80), RGBAColor(r: 0.17, g: 0.20, b: 0.70)]
        case .warmSunset:
            return [RGBAColor(r: 0.98, g: 0.44, b: 0.41), RGBAColor(r: 0.99, g: 0.73, b: 0.36)]
        case .emeraldMist:
            return [RGBAColor(r: 0.07, g: 0.60, b: 0.56), RGBAColor(r: 0.22, g: 0.94, b: 0.49)]
        case .studioSlate:
            return [RGBAColor(r: 0.14, g: 0.16, b: 0.20), RGBAColor(r: 0.07, g: 0.08, b: 0.10)]
        case .auroraViolet:
            return [RGBAColor(r: 0.40, g: 0.25, b: 0.92), RGBAColor(r: 0.85, g: 0.27, b: 0.68)]
        case .crimsonGlow:
            return [RGBAColor(r: 0.76, g: 0.08, b: 0.20), RGBAColor(r: 0.15, g: 0.04, b: 0.22)]
        case .nordicIce:
            return [RGBAColor(r: 0.78, g: 0.88, b: 0.96), RGBAColor(r: 0.55, g: 0.71, b: 0.88)]
        case .amberSand:
            return [RGBAColor(r: 0.95, g: 0.78, b: 0.52), RGBAColor(r: 0.86, g: 0.53, b: 0.35)]
        case .cyberNeon:
            return [RGBAColor(r: 0.0, g: 0.86, b: 0.87), RGBAColor(r: 0.99, g: 0.0, b: 1.0)]
        case .sakuraBloom:
            return [RGBAColor(r: 0.98, g: 0.76, b: 0.92), RGBAColor(r: 0.65, g: 0.76, b: 0.93)]
        case .deepSpace:
            return [RGBAColor(r: 0.06, g: 0.13, b: 0.15), RGBAColor(r: 0.17, g: 0.33, b: 0.39)]
        case .mintCloud:
            return [RGBAColor(r: 0.66, g: 1.0, b: 0.47), RGBAColor(r: 0.47, g: 1.0, b: 0.84)]
        case .royalGold:
            return [RGBAColor(r: 0.79, g: 0.61, b: 0.24), RGBAColor(r: 0.26, g: 0.20, b: 0.12)]
        case .obsidianGlass:
            return [RGBAColor(r: 0.22, g: 0.24, b: 0.28), RGBAColor(r: 0.09, g: 0.10, b: 0.12)]
        case .coralReef:
            return [RGBAColor(r: 1.0, g: 0.37, b: 0.43), RGBAColor(r: 1.0, g: 0.76, b: 0.44)]
        case .midnightIndigo:
            return [RGBAColor(r: 0.12, g: 0.11, b: 0.34), RGBAColor(r: 0.28, g: 0.22, b: 0.60)]
        }
    }
}

public enum BackdropFillStyle: Codable, Equatable, Sendable {
    case none
    case gradient(GradientPresetID)
    case solid(RGBAColor)
    case customImage(String)
}

public enum AspectRatioPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case widescreen16x9 = "16:9"
    case standard4x3 = "4:3"
    case square1x1 = "1:1"
    case vertical9x16 = "9:16"

    public var id: String { rawValue }

    public var numericRatio: Double? {
        switch self {
        case .auto: return nil
        case .widescreen16x9: return 16.0 / 9.0
        case .standard4x3: return 4.0 / 3.0
        case .square1x1: return 1.0
        case .vertical9x16: return 9.0 / 16.0
        }
    }
}

public struct BackgroundStyle: Codable, Equatable, Sendable {
    public var windowBackdropMode: WindowBackdropMode
    public var fillStyle: BackdropFillStyle
    public var padding: Double
    public var cornerRadius: Double
    public var shadowIntensity: Double
    public var autoBalanceInset: Bool
    public var aspectRatio: AspectRatioPreset
    public var watermarkImagePath: String?
    public var watermarkOpacity: Double

    public init(
        windowBackdropMode: WindowBackdropMode = .transparent,
        fillStyle: BackdropFillStyle = .none,
        padding: Double = 0,
        cornerRadius: Double = 12,
        shadowIntensity: Double = 0.45,
        autoBalanceInset: Bool = false,
        aspectRatio: AspectRatioPreset = .auto,
        watermarkImagePath: String? = nil,
        watermarkOpacity: Double = 0.75
    ) {
        self.windowBackdropMode = windowBackdropMode
        self.fillStyle = fillStyle
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.shadowIntensity = shadowIntensity
        self.autoBalanceInset = autoBalanceInset
        self.aspectRatio = aspectRatio
        self.watermarkImagePath = watermarkImagePath
        self.watermarkOpacity = watermarkOpacity
    }

    public var hasStyledFraming: Bool {
        if windowBackdropMode == .styled { return true }
        if case .none = fillStyle { return padding > 0 }
        return true
    }
}

public struct BrandPreset: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var customName: String
    public var builtInNameKeyRaw: String?
    public var style: BackgroundStyle

    public init(id: UUID = UUID(), customName: String, builtInNameKey: L10nKey? = nil, style: BackgroundStyle) {
        self.id = id
        self.customName = customName
        self.builtInNameKeyRaw = builtInNameKey?.rawValue
        self.style = style
    }

    @MainActor
    public var localizedDisplayName: String {
        if let raw = builtInNameKeyRaw, let key = L10nKey(rawValue: raw) {
            return LocalizationManager.shared.tr(key)
        }
        return customName
    }

    public static var defaultPresets: [BrandPreset] {
        [
            BrandPreset(
                customName: "Ocean Breeze",
                builtInNameKey: .bgPresetDefaultOcean,
                style: BackgroundStyle(windowBackdropMode: .styled, fillStyle: .gradient(.oceanBreeze), padding: 64, cornerRadius: 16, shadowIntensity: 0.55, autoBalanceInset: true)
            ),
            BrandPreset(
                customName: "Warm Sunset",
                builtInNameKey: .bgPresetDefaultSunset,
                style: BackgroundStyle(windowBackdropMode: .styled, fillStyle: .gradient(.warmSunset), padding: 64, cornerRadius: 16, shadowIntensity: 0.50, autoBalanceInset: true)
            ),
            BrandPreset(
                customName: "Emerald Mist",
                builtInNameKey: .bgPresetDefaultForest,
                style: BackgroundStyle(windowBackdropMode: .styled, fillStyle: .gradient(.emeraldMist), padding: 56, cornerRadius: 14, shadowIntensity: 0.45, autoBalanceInset: false)
            ),
            BrandPreset(
                customName: "Studio Slate",
                builtInNameKey: .bgPresetDefaultNoir,
                style: BackgroundStyle(windowBackdropMode: .styled, fillStyle: .gradient(.studioSlate), padding: 72, cornerRadius: 18, shadowIntensity: 0.65, autoBalanceInset: false)
            )
        ]
    }
}

// MARK: - Non-Destructive Vector Annotation Tree

public enum AnnotationToolKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case select
    case cropExpand
    case arrow
    case curvedArrow
    case doubleArrow
    case rectangle
    case filledRectangle
    case ellipse
    case line
    case pen
    case highlighter
    case stepCounter
    case text
    case redactBlur
    case redactPixelate
    case redactSolid
    case spotlight
    case loupe
    case stickerImage
    case background

    public var id: String { rawValue }
}

public enum ShapeGeometryKind: String, Codable, Sendable {
    case rectangle
    case filledRectangle
    case ellipse
    case line
}

public enum RedactStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case pixelate
    case securePixelate
    case smoothBlur
    case secureBlur
    case solid

    public var id: String { rawValue }
}

public enum ArrowBodyStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case tapered
    case classic

    public var id: String { rawValue }
}

public enum StrokeDashPattern: String, Codable, CaseIterable, Identifiable, Sendable {
    case solid
    case dashed
    case dotted

    public var id: String { rawValue }
}

public enum ShapeFillMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case outline
    case solid
    case highlightTint

    public var id: String { rawValue }
}

public enum TextBoxStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case pillSolid
    case pillTranslucent
    case outlined
    case plain

    public var id: String { rawValue }
}

public enum CanvasResizeHandle: CaseIterable, Sendable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left
}

public struct AnnotationItem: Codable, Equatable, Identifiable, Sendable {
    public enum Payload: Codable, Equatable, Sendable {
        case arrow(start: CGPoint, controlPoint: CGPoint?, end: CGPoint, isDoubleHeaded: Bool, color: RGBAColor, lineWidth: Double)
        case shape(kind: ShapeGeometryKind, start: CGPoint, end: CGPoint, cornerRadius: Double, color: RGBAColor, lineWidth: Double)
        case freehand(points: [CGPoint], isHighlighter: Bool, color: RGBAColor, lineWidth: Double)
        case stepCounter(center: CGPoint, tailTarget: CGPoint?, number: Int, useLetters: Bool, color: RGBAColor, radius: Double)
        case text(origin: CGPoint, text: String, fontSize: Double, textColor: RGBAColor, pillFill: RGBAColor?, hasOutline: Bool)
        case redact(rect: CGRect, style: RedactStyle, intensity: Double, solidColor: RGBAColor)
        case spotlight(rect: CGRect, isEllipse: Bool, cornerRadius: Double)
        case loupe(center: CGPoint, radius: Double, magnification: Double, borderColor: RGBAColor)
        case stickerImage(rect: CGRect, imageFilename: String, opacity: Double)
    }

    public var id: UUID
    public var payload: Payload
    public var arrowBodyStyle: ArrowBodyStyle
    public var dashPattern: StrokeDashPattern
    public var shapeFillMode: ShapeFillMode
    public var textBoxStyle: TextBoxStyle
    public var hasShadow: Bool
    public var spotlightDimOpacity: Double

    public init(
        id: UUID = UUID(),
        payload: Payload,
        arrowBodyStyle: ArrowBodyStyle = .tapered,
        dashPattern: StrokeDashPattern = .solid,
        shapeFillMode: ShapeFillMode? = nil,
        textBoxStyle: TextBoxStyle = .pillSolid,
        hasShadow: Bool = true,
        spotlightDimOpacity: Double = 0.58
    ) {
        self.id = id
        self.payload = payload
        self.arrowBodyStyle = arrowBodyStyle
        self.dashPattern = dashPattern
        if let explicitFill = shapeFillMode {
            self.shapeFillMode = explicitFill
        } else if case .shape(let kind, _, _, _, _, _) = payload, kind == .filledRectangle {
            self.shapeFillMode = .solid
        } else {
            self.shapeFillMode = .outline
        }
        self.textBoxStyle = textBoxStyle
        self.hasShadow = hasShadow
        self.spotlightDimOpacity = min(max(spotlightDimOpacity, 0.20), 0.92)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case payload
        case arrowBodyStyle
        case dashPattern
        case shapeFillMode
        case textBoxStyle
        case hasShadow
        case spotlightDimOpacity
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try c.decode(UUID.self, forKey: .id)
        let decodedPayload = try c.decode(Payload.self, forKey: .payload)
        let body = try c.decodeIfPresent(ArrowBodyStyle.self, forKey: .arrowBodyStyle) ?? .tapered
        let dash = try c.decodeIfPresent(StrokeDashPattern.self, forKey: .dashPattern) ?? .solid
        let fill = try c.decodeIfPresent(ShapeFillMode.self, forKey: .shapeFillMode)
        let textStyle = try c.decodeIfPresent(TextBoxStyle.self, forKey: .textBoxStyle) ?? .pillSolid
        let shadow = try c.decodeIfPresent(Bool.self, forKey: .hasShadow) ?? true
        let dim = try c.decodeIfPresent(Double.self, forKey: .spotlightDimOpacity) ?? 0.58
        self.init(
            id: decodedID,
            payload: decodedPayload,
            arrowBodyStyle: body,
            dashPattern: dash,
            shapeFillMode: fill,
            textBoxStyle: textStyle,
            hasShadow: shadow,
            spotlightDimOpacity: dim
        )
    }

    public var boundingBox: CGRect {
        switch payload {
        case let .arrow(start, control, end, _, _, lineWidth):
            var minX = min(start.x, end.x)
            var maxX = max(start.x, end.x)
            var minY = min(start.y, end.y)
            var maxY = max(start.y, end.y)
            if let cp = control {
                minX = min(minX, cp.x)
                maxX = max(maxX, cp.x)
                minY = min(minY, cp.y)
                maxY = max(maxY, cp.y)
            }
            let pad = max(lineWidth * 3, 16)
            return CGRect(x: minX - pad, y: minY - pad, width: (maxX - minX) + pad * 2, height: (maxY - minY) + pad * 2)

        case let .shape(_, start, end, _, _, lineWidth):
            let r = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            return r.insetBy(dx: -max(lineWidth, 8), dy: -max(lineWidth, 8))

        case let .freehand(points, _, _, lineWidth):
            guard let first = points.first else { return .zero }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in points {
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                .insetBy(dx: -lineWidth, dy: -lineWidth)

        case let .stepCounter(center, tail, _, _, _, radius):
            var rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            if let t = tail {
                rect = rect.union(CGRect(x: t.x - 4, y: t.y - 4, width: 8, height: 8))
            }
            return rect

        case let .text(origin, text, fontSize, _, _, _):
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            let maxChars = max(lines.map(\.count).max() ?? 1, 2)
            let width = Double(maxChars) * fontSize * 0.65 + 24
            let height = Double(max(lines.count, 1)) * fontSize * 1.35 + 16
            return CGRect(x: origin.x, y: origin.y, width: width, height: height)

        case let .redact(rect, _, _, _):
            return rect.standardized

        case let .spotlight(rect, _, _):
            return rect.standardized

        case let .loupe(center, radius, _, _):
            return CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)

        case let .stickerImage(rect, _, _):
            return rect.standardized
        }
    }

    public mutating func translate(by delta: CGSize) {
        switch payload {
        case let .arrow(s, cp, e, dbl, col, lw):
            let ncp = cp.map { CGPoint(x: $0.x + delta.width, y: $0.y + delta.height) }
            payload = .arrow(
                start: CGPoint(x: s.x + delta.width, y: s.y + delta.height),
                controlPoint: ncp,
                end: CGPoint(x: e.x + delta.width, y: e.y + delta.height),
                isDoubleHeaded: dbl,
                color: col,
                lineWidth: lw
            )
        case let .shape(kind, s, e, cr, col, lw):
            payload = .shape(
                kind: kind,
                start: CGPoint(x: s.x + delta.width, y: s.y + delta.height),
                end: CGPoint(x: e.x + delta.width, y: e.y + delta.height),
                cornerRadius: cr,
                color: col,
                lineWidth: lw
            )
        case let .freehand(pts, hi, col, lw):
            payload = .freehand(
                points: pts.map { CGPoint(x: $0.x + delta.width, y: $0.y + delta.height) },
                isHighlighter: hi,
                color: col,
                lineWidth: lw
            )
        case let .stepCounter(c, tail, num, letters, col, r):
            payload = .stepCounter(
                center: CGPoint(x: c.x + delta.width, y: c.y + delta.height),
                tailTarget: tail.map { CGPoint(x: $0.x + delta.width, y: $0.y + delta.height) },
                number: num,
                useLetters: letters,
                color: col,
                radius: r
            )
        case let .text(origin, txt, fs, tc, pf, out):
            payload = .text(
                origin: CGPoint(x: origin.x + delta.width, y: origin.y + delta.height),
                text: txt,
                fontSize: fs,
                textColor: tc,
                pillFill: pf,
                hasOutline: out
            )
        case let .redact(rect, st, inten, sc):
            payload = .redact(rect: rect.offsetBy(dx: delta.width, dy: delta.height), style: st, intensity: inten, solidColor: sc)
        case let .spotlight(rect, ell, cr):
            payload = .spotlight(rect: rect.offsetBy(dx: delta.width, dy: delta.height), isEllipse: ell, cornerRadius: cr)
        case let .loupe(c, r, mag, bc):
            payload = .loupe(center: CGPoint(x: c.x + delta.width, y: c.y + delta.height), radius: r, magnification: mag, borderColor: bc)
        case let .stickerImage(rect, file, op):
            payload = .stickerImage(rect: rect.offsetBy(dx: delta.width, dy: delta.height), imageFilename: file, opacity: op)
        }
    }

    // MARK: - V2 Direct Handle Deformation & Contextual Property Mutators

    /// Geometric rectangular frame for 8-handle resizable items (shapes, redactions, spotlights, stickers).
    public var resizableRect: CGRect? {
        switch payload {
        case let .shape(kind, start, end, _, _, _) where kind != .line:
            return CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
        case let .redact(rect, _, _, _):
            return rect.standardized
        case let .spotlight(rect, _, _):
            return rect.standardized
        case let .stickerImage(rect, _, _):
            return rect.standardized
        default:
            return nil
        }
    }

    public mutating func setResizableRect(_ newRect: CGRect) {
        let std = CGRect(
            x: newRect.minX,
            y: newRect.minY,
            width: max(4, newRect.width),
            height: max(4, newRect.height)
        )
        switch payload {
        case let .shape(kind, _, _, cr, col, lw) where kind != .line:
            payload = .shape(
                kind: kind,
                start: CGPoint(x: std.minX, y: std.minY),
                end: CGPoint(x: std.maxX, y: std.maxY),
                cornerRadius: cr,
                color: col,
                lineWidth: lw
            )
        case let .redact(_, style, intensity, solidColor):
            payload = .redact(rect: std, style: style, intensity: intensity, solidColor: solidColor)
        case let .spotlight(_, isEllipse, cr):
            payload = .spotlight(rect: std, isEllipse: isEllipse, cornerRadius: cr)
        case let .stickerImage(_, filename, opacity):
            payload = .stickerImage(rect: std, imageFilename: filename, opacity: opacity)
        default:
            break
        }
    }

    public static func applyHandleDrag(
        initialRect: CGRect,
        handle: CanvasResizeHandle,
        currentPoint: CGPoint,
        lockSquareAspect: Bool = false
    ) -> CGRect {
        var minX = initialRect.minX
        var maxX = initialRect.maxX
        var minY = initialRect.minY
        var maxY = initialRect.maxY

        switch handle {
        case .topLeft:
            minX = min(currentPoint.x, maxX - 6)
            minY = min(currentPoint.y, maxY - 6)
        case .top:
            minY = min(currentPoint.y, maxY - 6)
        case .topRight:
            maxX = max(currentPoint.x, minX + 6)
            minY = min(currentPoint.y, maxY - 6)
        case .right:
            maxX = max(currentPoint.x, minX + 6)
        case .bottomRight:
            maxX = max(currentPoint.x, minX + 6)
            maxY = max(currentPoint.y, minY + 6)
        case .bottom:
            maxY = max(currentPoint.y, minY + 6)
        case .bottomLeft:
            minX = min(currentPoint.x, maxX - 6)
            maxY = max(currentPoint.y, minY + 6)
        case .left:
            minX = min(currentPoint.x, maxX - 6)
        }

        if lockSquareAspect {
            let side = max(maxX - minX, maxY - minY)
            switch handle {
            case .topLeft:
                minX = maxX - side
                minY = maxY - side
            case .topRight:
                maxX = minX + side
                minY = maxY - side
            case .bottomLeft:
                minX = maxX - side
                maxY = minY + side
            default:
                maxX = minX + side
                maxY = minY + side
            }
        }
        return CGRect(x: minX, y: minY, width: max(4, maxX - minX), height: max(4, maxY - minY))
    }

    /// Quadratic Bezier visual midpoint on curve (`t = 0.5`): `0.25*S + 0.5*C + 0.25*E`.
    public static func arrowMidpointHandle(start: CGPoint, controlPoint: CGPoint?, end: CGPoint) -> CGPoint {
        guard let cp = controlPoint else {
            return CGPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5)
        }
        return CGPoint(
            x: 0.25 * start.x + 0.5 * cp.x + 0.25 * end.x,
            y: 0.25 * start.y + 0.5 * cp.y + 0.25 * end.y
        )
    }

    /// Inverse Bezier solve so the curve passes directly under the user's dragged midpoint handle (`C = 2*M - 0.5*(S + E)`).
    public static func controlPointForMidpoint(_ mid: CGPoint, start: CGPoint, end: CGPoint) -> CGPoint {
        CGPoint(
            x: 2.0 * mid.x - 0.5 * (start.x + end.x),
            y: 2.0 * mid.y - 0.5 * (start.y + end.y)
        )
    }

    public mutating func applyColor(_ newColor: RGBAColor) {
        switch payload {
        case let .arrow(s, cp, e, dbl, _, lw):
            payload = .arrow(start: s, controlPoint: cp, end: e, isDoubleHeaded: dbl, color: newColor, lineWidth: lw)
        case let .shape(kind, s, e, cr, _, lw):
            payload = .shape(kind: kind, start: s, end: e, cornerRadius: cr, color: newColor, lineWidth: lw)
        case let .freehand(pts, hi, _, lw):
            payload = .freehand(points: pts, isHighlighter: hi, color: newColor, lineWidth: lw)
        case let .stepCounter(c, tail, num, letters, _, r):
            payload = .stepCounter(center: c, tailTarget: tail, number: num, useLetters: letters, color: newColor, radius: r)
        case let .text(origin, txt, fs, _, pf, out):
            let updatedPill: RGBAColor?
            switch textBoxStyle {
            case .pillSolid:
                updatedPill = newColor
            case .pillTranslucent:
                updatedPill = RGBAColor(r: newColor.r, g: newColor.g, b: newColor.b, a: 0.28)
            case .outlined, .plain:
                updatedPill = pf == nil ? nil : newColor
            }
            let fg: RGBAColor = (textBoxStyle == .pillSolid) ? .white : newColor
            payload = .text(origin: origin, text: txt, fontSize: fs, textColor: fg, pillFill: updatedPill, hasOutline: out)
        case let .redact(rect, st, inten, _):
            payload = .redact(rect: rect, style: st, intensity: inten, solidColor: newColor)
        case let .loupe(c, r, mag, _):
            payload = .loupe(center: c, radius: r, magnification: mag, borderColor: newColor)
        case .spotlight, .stickerImage:
            break
        }
    }

    public mutating func applyStrokeWidth(_ width: Double) {
        let clamped = min(max(width, 1.0), 36.0)
        switch payload {
        case let .arrow(s, cp, e, dbl, col, _):
            payload = .arrow(start: s, controlPoint: cp, end: e, isDoubleHeaded: dbl, color: col, lineWidth: clamped)
        case let .shape(kind, s, e, cr, col, _):
            payload = .shape(kind: kind, start: s, end: e, cornerRadius: cr, color: col, lineWidth: clamped)
        case let .freehand(pts, hi, col, _):
            payload = .freehand(points: pts, isHighlighter: hi, color: col, lineWidth: clamped)
        default:
            break
        }
    }

    public mutating func applyRedact(style: RedactStyle? = nil, intensity: Double? = nil) {
        guard case let .redact(rect, oldStyle, oldIntensity, solidColor) = payload else { return }
        payload = .redact(
            rect: rect,
            style: style ?? oldStyle,
            intensity: min(max(intensity ?? oldIntensity, 0.10), 1.0),
            solidColor: solidColor
        )
    }
}

public struct AnnotationDocument: Codable, Equatable, Sendable {
    public var items: [AnnotationItem]
    public var cropRect: CGRect?
    public var canvasExpansion: EdgeInsetsModel
    public var quarterTurnsClockwise: Int
    public var flipHorizontal: Bool
    public var flipVertical: Bool
    public var resizedPixelWidth: Int?
    public var resizedPixelHeight: Int?
    public var backgroundStyle: BackgroundStyle

    public init(
        items: [AnnotationItem] = [],
        cropRect: CGRect? = nil,
        canvasExpansion: EdgeInsetsModel = .zero,
        quarterTurnsClockwise: Int = 0,
        flipHorizontal: Bool = false,
        flipVertical: Bool = false,
        resizedPixelWidth: Int? = nil,
        resizedPixelHeight: Int? = nil,
        backgroundStyle: BackgroundStyle = BackgroundStyle()
    ) {
        self.items = items
        self.cropRect = cropRect
        self.canvasExpansion = canvasExpansion
        self.quarterTurnsClockwise = ((quarterTurnsClockwise % 4) + 4) % 4
        self.flipHorizontal = flipHorizontal
        self.flipVertical = flipVertical
        self.resizedPixelWidth = resizedPixelWidth
        self.resizedPixelHeight = resizedPixelHeight
        self.backgroundStyle = backgroundStyle
    }
}

// MARK: - Bundle Manifests (.lshot & .lshotrec)

public struct CaptureManifest: Codable, Equatable, Identifiable, Sendable {
    public var schemaVersion: Int
    public var id: UUID
    public var createdAt: Date
    public var kind: CaptureKind
    public var sourceAppName: String?
    public var sourceBundleID: String?
    public var windowTitle: String?
    public var backingScaleFactor: Double
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var hasIsolatedWindowLayer: Bool
    public var omitWindowShadowByDefault: Bool
    public var isTiledScrolling: Bool
    public var tileFilenames: [String]
    public var isStarred: Bool
    public var recognizedTextSnippet: String?
    public var durationSeconds: Double?
    public var isRawTracksSlimmed: Bool

    public init(
        schemaVersion: Int = 1,
        id: UUID = UUID(),
        createdAt: Date = Date(),
        kind: CaptureKind,
        sourceAppName: String? = nil,
        sourceBundleID: String? = nil,
        windowTitle: String? = nil,
        backingScaleFactor: Double = 2.0,
        pixelWidth: Int,
        pixelHeight: Int,
        hasIsolatedWindowLayer: Bool = false,
        omitWindowShadowByDefault: Bool = false,
        isTiledScrolling: Bool = false,
        tileFilenames: [String] = [],
        isStarred: Bool = false,
        recognizedTextSnippet: String? = nil,
        durationSeconds: Double? = nil,
        isRawTracksSlimmed: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.createdAt = createdAt
        self.kind = kind
        self.sourceAppName = sourceAppName
        self.sourceBundleID = sourceBundleID
        self.windowTitle = windowTitle
        self.backingScaleFactor = backingScaleFactor
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.hasIsolatedWindowLayer = hasIsolatedWindowLayer
        self.omitWindowShadowByDefault = omitWindowShadowByDefault
        self.isTiledScrolling = isTiledScrolling
        self.tileFilenames = tileFilenames
        self.isStarred = isStarred
        self.recognizedTextSnippet = recognizedTextSnippet
        self.durationSeconds = durationSeconds
        self.isRawTracksSlimmed = isRawTracksSlimmed
    }
}

// MARK: - Recording & Studio Mode Models (.lshotrec)

public enum TelemetryEventKind: Codable, Equatable, Sendable {
    case move
    case leftDown
    case leftUp
    case rightDown
    case rightUp
    case scroll(dx: Double, dy: Double)
    case keystroke(label: String)
}

public struct TelemetrySample: Codable, Equatable, Sendable {
    public var timestamp: Double
    public var normalizedX: Double
    public var normalizedY: Double
    public var cursorID: String
    public var event: TelemetryEventKind

    public init(
        timestamp: Double,
        normalizedX: Double,
        normalizedY: Double,
        cursorID: String = "arrow",
        event: TelemetryEventKind = .move
    ) {
        self.timestamp = timestamp
        self.normalizedX = normalizedX
        self.normalizedY = normalizedY
        self.cursorID = cursorID
        self.event = event
    }
}

public enum MotionBlurLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case subtle
    case balanced
    case cinematic

    public var id: String { rawValue }

    public var strengthFactor: Double {
        switch self {
        case .off: return 0.0
        case .subtle: return 0.35
        case .balanced: return 0.70
        case .cinematic: return 1.15
        }
    }
}

public enum ZoomTrackingMode: Codable, Equatable, Sendable {
    case followCursor
    case manual(normalizedCenter: CGPoint)
}

public struct StudioZoomBlock: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var startTime: Double
    public var endTime: Double
    public var scale: Double
    public var mode: ZoomTrackingMode
    public var transitionDuration: Double

    public init(
        id: UUID = UUID(),
        startTime: Double,
        endTime: Double,
        scale: Double = 1.85,
        mode: ZoomTrackingMode = .followCursor,
        transitionDuration: Double = 0.38
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = max(endTime, startTime + 0.25)
        self.scale = min(max(scale, 1.1), 3.5)
        self.mode = mode
        self.transitionDuration = min(max(transitionDuration, 0.1), 1.5)
    }
}

public struct StudioTimelineSegment: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var sourceStart: Double
    public var sourceEnd: Double
    public var isCut: Bool
    public var speedMultiplier: Double

    public init(
        id: UUID = UUID(),
        sourceStart: Double,
        sourceEnd: Double,
        isCut: Bool = false,
        speedMultiplier: Double = 1.0
    ) {
        self.id = id
        self.sourceStart = sourceStart
        self.sourceEnd = max(sourceEnd, sourceStart)
        self.isCut = isCut
        self.speedMultiplier = min(max(speedMultiplier, 0.25), 8.0)
    }

    public var effectiveDuration: Double {
        guard !isCut else { return 0 }
        return (sourceEnd - sourceStart) / speedMultiplier
    }
}

public enum WebcamShapeStyle: String, Codable, CaseIterable, Sendable {
    case circle
    case squircle
}

public struct WebcamStudioConfig: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    public var shape: WebcamShapeStyle
    public var normalizedPosition: CGPoint
    public var relativeWidth: Double
    public var autoDuckDuringZoom: Bool

    public init(
        isEnabled: Bool = true,
        shape: WebcamShapeStyle = .squircle,
        normalizedPosition: CGPoint = CGPoint(x: 0.88, y: 0.15),
        relativeWidth: Double = 0.20,
        autoDuckDuringZoom: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.shape = shape
        self.normalizedPosition = normalizedPosition
        self.relativeWidth = min(max(relativeWidth, 0.08), 0.45)
        self.autoDuckDuringZoom = autoDuckDuringZoom
    }
}

public struct KeystrokeStudioConfig: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    public var fontSize: Double
    public var darkTheme: Bool
    public var bottomNormalizedY: Double
    public var suppressedTimestamps: Set<Int>

    public init(
        isEnabled: Bool = true,
        fontSize: Double = 20,
        darkTheme: Bool = true,
        bottomNormalizedY: Double = 0.10,
        suppressedTimestamps: Set<Int> = []
    ) {
        self.isEnabled = isEnabled
        self.fontSize = fontSize
        self.darkTheme = darkTheme
        self.bottomNormalizedY = bottomNormalizedY
        self.suppressedTimestamps = suppressedTimestamps
    }
}

public struct StudioProject: Codable, Equatable, Sendable {
    public var duration: Double
    public var frameRate: Int
    public var segments: [StudioTimelineSegment]
    public var zoomBlocks: [StudioZoomBlock]
    public var cursorScale: Double
    public var cursorSmoothing: Double
    public var autoHideIdleCursor: Bool
    public var showClickRipples: Bool
    public var clickRippleColor: RGBAColor
    public var motionBlur: MotionBlurLevel
    public var webcam: WebcamStudioConfig
    public var keystrokes: KeystrokeStudioConfig
    public var backgroundStyle: BackgroundStyle
    public var outputAspectRatio: AspectRatioPreset
    public var systemAudioGain: Double
    public var micAudioGain: Double

    public init(
        duration: Double,
        frameRate: Int = 60,
        segments: [StudioTimelineSegment]? = nil,
        zoomBlocks: [StudioZoomBlock] = [],
        cursorScale: Double = 1.45,
        cursorSmoothing: Double = 0.68,
        autoHideIdleCursor: Bool = true,
        showClickRipples: Bool = true,
        clickRippleColor: RGBAColor = .cyan,
        motionBlur: MotionBlurLevel = .balanced,
        webcam: WebcamStudioConfig = WebcamStudioConfig(),
        keystrokes: KeystrokeStudioConfig = KeystrokeStudioConfig(),
        backgroundStyle: BackgroundStyle = BackgroundStyle(
            windowBackdropMode: .styled,
            fillStyle: .gradient(.oceanBreeze),
            padding: 56,
            cornerRadius: 16,
            shadowIntensity: 0.55
        ),
        outputAspectRatio: AspectRatioPreset = .auto,
        systemAudioGain: Double = 1.0,
        micAudioGain: Double = 1.0
    ) {
        self.duration = max(duration, 0.1)
        self.frameRate = frameRate
        self.segments = segments ?? [StudioTimelineSegment(sourceStart: 0, sourceEnd: max(duration, 0.1))]
        self.zoomBlocks = zoomBlocks
        self.cursorScale = cursorScale
        self.cursorSmoothing = cursorSmoothing
        self.autoHideIdleCursor = autoHideIdleCursor
        self.showClickRipples = showClickRipples
        self.clickRippleColor = clickRippleColor
        self.motionBlur = motionBlur
        self.webcam = webcam
        self.keystrokes = keystrokes
        self.backgroundStyle = backgroundStyle
        self.outputAspectRatio = outputAspectRatio
        self.systemAudioGain = systemAudioGain
        self.micAudioGain = micAudioGain
    }

    public var totalOutputDuration: Double {
        segments.reduce(0) { $0 + $1.effectiveDuration }
    }
}
