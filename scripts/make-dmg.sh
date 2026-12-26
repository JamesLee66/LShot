#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX15.5.sdk"
export CLANG_MODULE_CACHE_PATH="/tmp/lshot-clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="/tmp/lshot-spm-modcache"
mkdir -p /tmp/lshot-swift-modcache /tmp/lshot-clang-cache /tmp/lshot-spm-modcache

SKIP_BUILD=0
TARGET_ARCH="all"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-build)
            SKIP_BUILD=1
            shift
            ;;
        --arch)
            TARGET_ARCH="${2:-all}"
            shift 2
            ;;
        --arch=*)
            TARGET_ARCH="${1#*=}"
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [--skip-build] [--arch all|universal|arm64|x86_64]"
            echo "  --skip-build          Reuse already compiled release binaries without rebuilding"
            echo "  --arch <mode>         Package 'all' (universal + arm64 + x86_64, default) or a single variant"
            echo "  LSHOT_DMG_SKIP_LAYOUT=1  Skip Finder AppleScript window layout"
            echo "  LSHOT_NOTARY_PROFILE  Keychain profile name for notarytool (default: lshot-notary)"
            exit 0
            ;;
        *)
            echo "❌ Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

case "$TARGET_ARCH" in
    all)
        ARCH_VARIANTS=(universal arm64 x86_64)
        ;;
    universal|arm64|x86_64)
        ARCH_VARIANTS=("$TARGET_ARCH")
        ;;
    *)
        echo "❌ Invalid --arch '$TARGET_ARCH' (expected: all | universal | arm64 | x86_64)" >&2
        exit 1
        ;;
esac

# Detect Developer ID signing identity and notarization availability ONCE
IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 'Developer ID Application' | sed -E 's/.*"([^"]+)".*/\1/' || true)"
NOTARY_PROFILE="${LSHOT_NOTARY_PROFILE:-lshot-notary}"
WILL_NOTARIZE=0
SIGN_MODE="Ad-hoc"

if [[ -n "$IDENTITY" ]]; then
    echo "▶ Detected Developer ID identity: $IDENTITY"
    if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
        WILL_NOTARIZE=1
        SIGN_MODE="Developer ID notarized + stapled"
    else
        SIGN_MODE="Developer ID signed (not notarized)"
        echo "⚠️  Developer ID found, but keychain profile '$NOTARY_PROFILE' is unavailable — DMG(s) will be signed but not notarized."
    fi
else
    echo "▶ No Developer ID Application identity found — keeping ad-hoc signature."
fi

BG_MODE="adhoc"
if [[ "$WILL_NOTARIZE" -eq 1 ]]; then
    BG_MODE="notarized"
fi

BG_GEN_BIN="/tmp/lshot_dmg_bg_bin"
swiftc -sdk "$SDKROOT" -module-cache-path /tmp/lshot-swift-modcache \
    "$ROOT_DIR/scripts/dmg/make-dmg-background.swift" -o "$BG_GEN_BIN"

package_single_dmg() {
    local arch_tag="$1"
    local src_app_dir="$2"
    local version
    version="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$src_app_dir/Contents/Info.plist")"

    local dmg_name="LShot-${version}-${arch_tag}.dmg"
    local dmg_path="$ROOT_DIR/build/$dmg_name"
    local sha_file="${dmg_path}.sha256"
    local rw_path="$ROOT_DIR/build/LShot-rw-${arch_tag}.dmg"
    local vol_name="LShot"

    if [[ -n "$IDENTITY" ]]; then
        echo "▶ Re-signing $(basename "$src_app_dir") [$arch_tag] inside-out with Hardened Runtime..."
        if [[ -f "$src_app_dir/Contents/MacOS/lshot-cli" ]]; then
            codesign --force --options runtime --timestamp --sign "$IDENTITY" "$src_app_dir/Contents/MacOS/lshot-cli"
        fi
        if [[ -f "$src_app_dir/Contents/Resources/bin/lshot" ]]; then
            codesign --force --options runtime --timestamp --sign "$IDENTITY" "$src_app_dir/Contents/Resources/bin/lshot"
        fi
        codesign --force --options runtime --timestamp --entitlements "$ROOT_DIR/Resources/LShot.entitlements" --sign "$IDENTITY" "$src_app_dir"
    fi

    codesign --verify --deep --strict "$src_app_dir"

    local stage
    stage="$(mktemp -d /tmp/lshot-dmg.XXXXXX)"
    local device=""

    echo "▶ [$arch_tag] Staging DMG contents (archs: $(/usr/bin/lipo -archs "$src_app_dir/Contents/MacOS/LShot"))..."
    ditto "$src_app_dir" "$stage/LShot.app"
    ln -s /Applications "$stage/Applications"
    mkdir -p "$stage/.background"

    "$BG_GEN_BIN" "$stage/.background" "$BG_MODE"
    tiffutil -cathidpicheck \
        "$stage/.background/background.png" \
        "$stage/.background/background@2x.png" \
        -out "$stage/.background/background.tiff"
    rm -f "$stage/.background/background.png" "$stage/.background/background@2x.png"

    local size_mb=$(( $(du -sm "$stage" | cut -f1) + 40 ))
    rm -f "$rw_path"
    echo "▶ [$arch_tag] Creating temporary read-write DMG (${size_mb} MB)..."
    hdiutil create -srcfolder "$stage" -volname "$vol_name" -fs HFS+ -format UDRW -size "${size_mb}m" -ov "$rw_path"
    rm -rf "$stage"

    local mnt="/Volumes/$vol_name"
    if [[ -d "$mnt" ]]; then
        hdiutil detach "$mnt" -force >/dev/null 2>&1 || true
    fi

    echo "▶ [$arch_tag] Mounting read-write DMG for volume icon & Finder layout..."
    local attach_out
    attach_out="$(hdiutil attach -readwrite -noverify -noautoopen "$rw_path")"
    device="$(echo "$attach_out" | grep -E '^/dev/' | head -1 | awk '{print $1}')"
    mnt="$(echo "$attach_out" | grep -oE '/Volumes/.*' | head -1 || echo "/Volumes/$vol_name")"

    local layout_applied="No (skipped via LSHOT_DMG_SKIP_LAYOUT)"
    if [[ "${LSHOT_DMG_SKIP_LAYOUT:-0}" != "1" ]]; then
        echo "▶ [$arch_tag] Applying custom Finder window layout (90s timeout)..."
        if perl -e 'alarm 90; exec @ARGV' osascript <<'APPLESCRIPT'
tell application "Finder"
    tell disk "LShot"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {200, 120, 860, 548}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 128
        set text size of viewOptions to 13
        set background picture of viewOptions to file ".background:background.tiff"
        set position of item "LShot.app" of container window to {165, 185}
        set position of item "Applications" of container window to {495, 185}
        close
        open
        update without registering applications
        delay 2
        close
    end tell
end tell
APPLESCRIPT
        then
            sync
            if [[ -f "$mnt/.DS_Store" ]]; then
                layout_applied="Yes"
            else
                layout_applied="No (.DS_Store missing)"
            fi
        else
            layout_applied="No (AppleScript failed/timed out)"
        fi
    fi

    local volume_icon="No"
    local icon_src=""
    if [[ -f "$ROOT_DIR/build/AppIcon.icns" ]]; then
        icon_src="$ROOT_DIR/build/AppIcon.icns"
    elif [[ -f "$src_app_dir/Contents/Resources/AppIcon.icns" ]]; then
        icon_src="$src_app_dir/Contents/Resources/AppIcon.icns"
    fi
    if [[ -n "$icon_src" ]]; then
        rm -f "$mnt/.VolumeIcon.icns"
        cp "$icon_src" "$mnt/.VolumeIcon.icns"
        if SETFILE_BIN="$(xcrun --find SetFile 2>/dev/null)"; then
            "$SETFILE_BIN" -c icnC "$mnt/.VolumeIcon.icns" || true
            "$SETFILE_BIN" -a C "$mnt" || true
        else
            xattr -wx com.apple.FinderInfo 0000000000000000040000000000000000000000000000000000000000000000 "$mnt" || true
        fi
        sync
        if [[ -f "$mnt/.VolumeIcon.icns" ]]; then
            volume_icon="Yes"
        fi
    fi

    echo "▶ [$arch_tag] Detaching temporary volume ($device)..."
    local detached=0
    for attempt in 1 2 3; do
        if [[ "$attempt" -lt 3 ]]; then
            if hdiutil detach "$device" >/dev/null 2>&1; then
                detached=1
                break
            fi
        else
            if hdiutil detach "$device" -force >/dev/null 2>&1; then
                detached=1
                break
            fi
        fi
        sleep 2
    done
    if [[ "$detached" -ne 1 ]]; then
        rm -f "$rw_path"
        echo "❌ Failed to detach $device" >&2
        exit 1
    fi

    rm -f "$dmg_path"
    echo "▶ [$arch_tag] Compressing final ULFO DMG: $dmg_path"
    hdiutil convert "$rw_path" -format ULFO -ov -o "$dmg_path"
    rm -f "$rw_path"

    if [[ -n "$IDENTITY" ]]; then
        codesign --force --timestamp --sign "$IDENTITY" "$dmg_path"
        if [[ "$WILL_NOTARIZE" -eq 1 ]]; then
            xcrun notarytool submit "$dmg_path" --keychain-profile "$NOTARY_PROFILE" --wait
            xcrun stapler staple "$dmg_path"
            xcrun stapler validate "$dmg_path"
        fi
    fi

    echo "▶ [$arch_tag] Verifying DMG integrity and writing SHA-256 checksum..."
    hdiutil verify "$dmg_path"
    (cd "$ROOT_DIR/build" && shasum -a 256 "$dmg_name" > "${dmg_name}.sha256")

    local dmg_size sha_val
    dmg_size="$(du -h "$dmg_path" | awk '{print $1}')"
    sha_val="$(awk '{print $1}' "$sha_file")"

    echo ""
    echo "============================================================"
    echo "✅ [$arch_tag] DMG packaged successfully!"
    echo "   Path         : $dmg_path"
    echo "   Size         : $dmg_size"
    echo "   Signing Mode : $SIGN_MODE"
    echo "   Finder Layout: $layout_applied"
    echo "   Volume Icon  : $volume_icon"
    echo "   SHA-256      : $sha_val"
    echo "============================================================"
}

# Build step: compile arm64 & x86_64 once if not --skip-build, then assemble each requested variant
if [[ "$TARGET_ARCH" == "all" ]]; then
    if [[ "$SKIP_BUILD" -eq 0 ]]; then
        "$ROOT_DIR/scripts/bundle-app.sh" release universal "$ROOT_DIR/build/LShot.app"
    elif [[ ! -d "$ROOT_DIR/build/LShot.app" ]]; then
        LSHOT_REUSE_BUILT_BINS=1 "$ROOT_DIR/scripts/bundle-app.sh" release universal "$ROOT_DIR/build/LShot.app"
    fi

    LSHOT_REUSE_BUILT_BINS=1 "$ROOT_DIR/scripts/bundle-app.sh" release arm64 "$ROOT_DIR/build/LShot-arm64.app"
    LSHOT_REUSE_BUILT_BINS=1 "$ROOT_DIR/scripts/bundle-app.sh" release x86_64 "$ROOT_DIR/build/LShot-x86_64.app"

    package_single_dmg universal "$ROOT_DIR/build/LShot.app"
    package_single_dmg arm64 "$ROOT_DIR/build/LShot-arm64.app"
    package_single_dmg x86_64 "$ROOT_DIR/build/LShot-x86_64.app"

    rm -rf "$ROOT_DIR/build/LShot-arm64.app" "$ROOT_DIR/build/LShot-x86_64.app"
else
    SINGLE_OUT_APP="$ROOT_DIR/build/LShot.app"
    if [[ "$SKIP_BUILD" -eq 0 ]]; then
        "$ROOT_DIR/scripts/bundle-app.sh" release "$TARGET_ARCH" "$SINGLE_OUT_APP"
    fi
    package_single_dmg "$TARGET_ARCH" "$SINGLE_OUT_APP"
fi
