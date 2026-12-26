#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX15.5.sdk"
export CLANG_MODULE_CACHE_PATH="/tmp/lshot-clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="/tmp/lshot-spm-modcache"
BUILD_FLAGS=(--disable-sandbox --cache-path /tmp/lshot-spm-cache -Xswiftc -module-cache-path -Xswiftc /tmp/lshot-swift-modcache -Xcc -fmodules-cache-path=/tmp/lshot-clang-cache)

CONFIG="${1:-release}"
ARCH_MODE="${2:-universal}"
APP_DIR="${3:-$ROOT_DIR/build/LShot.app}"

build_arch_products() {
    local arch="$1"
    if [[ "${LSHOT_REUSE_BUILT_BINS:-0}" != "1" ]]; then
        echo "▶ Building LShot & lshot-cli ($CONFIG) for $arch (macOS 13.0+)..." >&2
        swift build -c "$CONFIG" --arch "$arch" --product LShot "${BUILD_FLAGS[@]}" >&2
        swift build -c "$CONFIG" --arch "$arch" --product lshot-cli "${BUILD_FLAGS[@]}" >&2
    fi
    swift build -c "$CONFIG" --arch "$arch" "${BUILD_FLAGS[@]}" --show-bin-path
}

CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR/bin"

case "$ARCH_MODE" in
    universal)
        ARM_BIN_DIR="$(build_arch_products arm64)"
        X86_BIN_DIR="$(build_arch_products x86_64)"
        echo "▶ Merging arm64 + x86_64 into Universal 2 Mach-O binaries..."
        /usr/bin/lipo -create "$ARM_BIN_DIR/LShot" "$X86_BIN_DIR/LShot" -output "$MACOS_DIR/LShot"
        /usr/bin/lipo -create "$ARM_BIN_DIR/lshot-cli" "$X86_BIN_DIR/lshot-cli" -output "$MACOS_DIR/lshot-cli"
        cp "$MACOS_DIR/lshot-cli" "$RES_DIR/bin/lshot"
        ;;
    arm64|x86_64)
        SINGLE_BIN_DIR="$(build_arch_products "$ARCH_MODE")"
        cp "$SINGLE_BIN_DIR/LShot" "$MACOS_DIR/LShot"
        cp "$SINGLE_BIN_DIR/lshot-cli" "$MACOS_DIR/lshot-cli"
        cp "$SINGLE_BIN_DIR/lshot-cli" "$RES_DIR/bin/lshot"
        ;;
    *)
        echo "❌ Unsupported architecture mode '$ARCH_MODE' (expected: universal | arm64 | x86_64)" >&2
        exit 1
        ;;
esac

chmod +x "$MACOS_DIR/LShot" "$MACOS_DIR/lshot-cli" "$RES_DIR/bin/lshot"

cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
printf "APPL????" > "$CONTENTS_DIR/PkgInfo"

# Create all 12 standard .lproj folders so macOS system file/print panels localize cleanly
for lang in en zh-Hans zh-Hant ja ko es fr de pt ru it tr; do
    mkdir -p "$RES_DIR/${lang}.lproj"
done

# Generate crisp native AppIcon.icns via ImageIO com.apple.icns if not already cached
ICON_CACHE="$ROOT_DIR/build/AppIcon.icns"
if [[ ! -f "$ICON_CACHE" ]]; then
    ICON_GEN_SRC="/tmp/lshot_make_icon.swift"
    ICON_GEN_BIN="/tmp/lshot_make_icon_bin"
    cat > "$ICON_GEN_SRC" << 'SWIFT_ICON'
import Foundation
import CoreGraphics
import ImageIO

let outURL = URL(fileURLWithPath: CommandLine.arguments[1])
let sizes = [16, 32, 64, 128, 256, 512, 1024]
guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, "com.apple.icns" as CFString, sizes.count, nil) else {
    exit(1)
}

for px in sizes {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { continue }
    let s = CGFloat(px)
    let pad = s * 0.08
    let rect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let path = CGPath(roundedRect: rect, cornerWidth: s * 0.22, cornerHeight: s * 0.22, transform: nil)
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let colors = [
        CGColor(srgbRed: 0.07, green: 0.52, blue: 0.96, alpha: 1.0),
        CGColor(srgbRed: 0.34, green: 0.20, blue: 0.88, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
    }
    ctx.restoreGState()

    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
    ctx.setLineWidth(max(1.5, s * 0.055))
    ctx.setLineCap(.round)
    let m = s * 0.24
    let b = s * 0.12
    ctx.move(to: CGPoint(x: m, y: s - m - b)); ctx.addLine(to: CGPoint(x: m, y: s - m)); ctx.addLine(to: CGPoint(x: m + b, y: s - m))
    ctx.move(to: CGPoint(x: s - m - b, y: s - m)); ctx.addLine(to: CGPoint(x: s - m, y: s - m)); ctx.addLine(to: CGPoint(x: s - m, y: s - m - b))
    ctx.move(to: CGPoint(x: m, y: m + b)); ctx.addLine(to: CGPoint(x: m, y: m)); ctx.addLine(to: CGPoint(x: m + b, y: m))
    ctx.move(to: CGPoint(x: s - m - b, y: m)); ctx.addLine(to: CGPoint(x: s - m, y: m)); ctx.addLine(to: CGPoint(x: s - m, y: m + b))
    ctx.strokePath()

    let r = s * 0.14
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96))
    ctx.fillEllipse(in: CGRect(x: s * 0.5 - r, y: s * 0.5 - r, width: r * 2, height: r * 2))

    if let cg = ctx.makeImage() {
        CGImageDestinationAddImage(dest, cg, nil)
    }
}
if !CGImageDestinationFinalize(dest) { exit(2) }
SWIFT_ICON
    swiftc -sdk "$SDKROOT" -module-cache-path /tmp/lshot-swift-modcache "$ICON_GEN_SRC" -o "$ICON_GEN_BIN"
    "$ICON_GEN_BIN" "$ICON_CACHE"
fi
cp "$ICON_CACHE" "$RES_DIR/AppIcon.icns"

ARCHS_VERIFY="$(/usr/bin/lipo -archs "$MACOS_DIR/LShot")"
echo "▶ Signing $(basename "$APP_DIR") [archs: $ARCHS_VERIFY] with local non-sandboxed entitlements..."
codesign --force --deep --sign - --identifier "com.lshot.app" --entitlements "$ROOT_DIR/Resources/LShot.entitlements" "$APP_DIR"

echo "✅ Packaged and signed: $APP_DIR [$ARCHS_VERIFY]"
