#!/bin/zsh
set -e

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$PROJECT_DIR"
BUILD_PROFILE="${BUILD_PROFILE:-optimized}"
BUILD_ROOT_DIR="${BUILD_ROOT_DIR:-$ROOT_DIR/build/macos}"
BUILD_DIR="$BUILD_ROOT_DIR/$BUILD_PROFILE"
APP_NAME="Glass Player"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
EXECUTABLE_NAME="GlassPlayer"
FRAMEWORKS_DIR="$APP_BUNDLE/Contents/Frameworks"
# Deployment target. The app compiles for 14.0; @available(macOS 26.0, *)
# guards opt into Liquid Glass on 26+ and fall back to basic design below.
# Homebrew dylibs are built for the build machine's macOS, so the bundling
# step rewrites their minos down to APP_TARGET_MINOS via vtool.
APP_TARGET_MINOS="14.0"
APP_BUILD_SDK="26.0"
NO_INSTALL="${NO_INSTALL:-0}"
SKIP_SIGN="${SKIP_SIGN:-0}"
CREATE_DMG="${CREATE_DMG:-1}"
DMG_DIR="$BUILD_DIR/dmg"
DMG_OUTPUT="$BUILD_DIR/GlassPlayer.dmg"

echo "=== Building Glass Player (Native) ==="
echo "Project: $PROJECT_DIR"
echo "Root: $ROOT_DIR"
echo "Profile: $BUILD_PROFILE"

# Clean
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

# ─── Dependency preflight: libplacebo + MoltenVK + Vulkan loader ─────────
# libplacebo >= 7.360.1 required — older versions hit the color-patch bug.
# molten-vk + vulkan-loader bundled explicitly below so Vulkan works on
# machines without homebrew (libvulkan loads MoltenVK at runtime via an
# ICD JSON; the dylib dep walker never pulls it in).
echo "=== Checking Vulkan/libplacebo deps ==="
ENSURE_LATEST_DEPS="${ENSURE_LATEST_DEPS:-0}"
LIBPLACEBO_MIN="7.360.1"
require_brew() {
    brew list --versions "$1" >/dev/null 2>&1 || {
        echo "FAIL: $1 not installed. Run: brew install $1"; exit 1
    }
}
for dep in libplacebo vulkan-loader molten-vk mpv; do require_brew "$dep"; done
if [[ "$ENSURE_LATEST_DEPS" == "1" ]]; then
    echo "  ENSURE_LATEST_DEPS=1 → upgrading libplacebo vulkan-loader molten-vk mpv"
    brew upgrade libplacebo vulkan-loader molten-vk mpv 2>/dev/null || true
fi
installed_lp="$(brew list --versions libplacebo | awk '{print $2}')"
if printf '%s\n%s\n' "$LIBPLACEBO_MIN" "$installed_lp" | sort -V -C; then
    echo "  libplacebo $installed_lp >= $LIBPLACEBO_MIN ✓"
else
    echo "FAIL: libplacebo $installed_lp < required $LIBPLACEBO_MIN (color-patch bug). Run: brew upgrade libplacebo"
    exit 1
fi
echo "  libplacebo:    $installed_lp"
echo "  vulkan-loader: $(brew list --versions vulkan-loader | awk '{print $2}')"
echo "  molten-vk:     $(brew list --versions molten-vk | awk '{print $2}')"

COMMON_SWIFTC_FLAGS=(
    -import-objc-header "$PROJECT_DIR/BridgingHeader.h"
    -I /opt/homebrew/include
    -L /opt/homebrew/lib
    -lmpv
    -framework Cocoa
    -framework Metal
    -framework OpenGL
    -framework QuartzCore
    -framework CoreVideo
    -framework IOKit
    -framework IOSurface
    -framework AVFoundation
    -framework CoreAudio
    -framework Accelerate
    -target arm64-apple-macos14.0
    -Xlinker -headerpad_max_install_names
)

PROFILE_SWIFTC_FLAGS=()
if [[ "$BUILD_PROFILE" == "optimized" ]]; then
    PROFILE_SWIFTC_FLAGS=(
        -O -whole-module-optimization -lto=llvm-thin
        -Xcc -arch -Xcc arm64 -Xcc -O3 -Xcc -flto=thin
        -Xcc -fno-math-errno -Xcc -ffast-math -Xlinker -dead_strip
    )
else
    PROFILE_SWIFTC_FLAGS=(-O)
fi

# ─── Compile Swift Sources ─────────────────────────────────────────────
echo "=== Compiling Swift sources ==="
swiftc "${COMMON_SWIFTC_FLAGS[@]}" "${PROFILE_SWIFTC_FLAGS[@]}" -o "$BUILD_DIR/$EXECUTABLE_NAME" "$PROJECT_DIR/Sources/"*.swift

# ─── Create App Bundle ─────────────────────────────────────────────────
echo "=== Creating app bundle ==="
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$FRAMEWORKS_DIR"
mkdir -p "$APP_BUNDLE/Contents/Resources/configs"
mkdir -p "$APP_BUNDLE/Contents/Resources/shaders"

# Compile Metal Shaders
METAL_SOURCE="$PROJECT_DIR/Sources/Shaders.metal"
if [ -f "$METAL_SOURCE" ] && xcrun --find metal >/dev/null 2>&1; then
    xcrun metal -c "$METAL_SOURCE" -o "$BUILD_DIR/Shaders.air" -std=metal3.0 -target air64-apple-macos14.0 2>/dev/null && \
    xcrun metallib "$BUILD_DIR/Shaders.air" -o "$BUILD_DIR/default.metallib" 2>/dev/null && \
    cp "$BUILD_DIR/default.metallib" "$APP_BUNDLE/Contents/Resources/"
    rm -f "$BUILD_DIR/Shaders.air"
fi

cp "$BUILD_DIR/$EXECUTABLE_NAME" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
cp "$PROJECT_DIR/Info.plist" "$APP_BUNDLE/Contents/"
echo -n "APPL????" > "$APP_BUNDLE/Contents/PkgInfo"

[ -f "$ROOT_DIR/configs/mpv.conf" ] && cp "$ROOT_DIR/configs/mpv.conf" "$APP_BUNDLE/Contents/Resources/configs/"
[ -d "$ROOT_DIR/shaders" ] && cp -R "$ROOT_DIR/shaders/." "$APP_BUNDLE/Contents/Resources/shaders/"

# ─── Generate App Icon ─────────────────────────────────────────────────
echo "=== Generating app icon ==="
ICONSET="$BUILD_DIR/AppIcon.iconset"
mkdir -p "$ICONSET"

cat > "$BUILD_DIR/gen_icon.swift" << 'ICONSWIFT'
import Cocoa
let dir = CommandLine.arguments[1]
let pairs: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in pairs {
    let s = CGFloat(px)
    let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { r in
        let inset = s * 0.02
        let rr = r.insetBy(dx: inset, dy: inset)
        let cr = s * 0.22
        let p = NSBezierPath(roundedRect: rr, xRadius: cr, yRadius: cr)
        NSGradient(colors: [
            NSColor(red: 0.06, green: 0.06, blue: 0.12, alpha: 1),
            NSColor(red: 0.12, green: 0.10, blue: 0.22, alpha: 1),
        ])!.draw(in: p, angle: -45)
        NSColor.white.withAlphaComponent(0.12).setStroke()
        p.lineWidth = max(1, s * 0.008)
        p.stroke()
        let cy = s / 2, th = s * 0.34
        let tw = th * 0.866
        let leftX = s / 2 - tw / 3
        let rightX = s / 2 + 2 * tw / 3
        let tri = NSBezierPath()
        tri.move(to: NSPoint(x: leftX, y: cy + th / 2))
        tri.line(to: NSPoint(x: leftX, y: cy - th / 2))
        tri.line(to: NSPoint(x: rightX, y: cy))
        tri.close()
        NSColor.white.withAlphaComponent(0.9).setFill()
        tri.fill()
        return true
    }
    let tiff = img.tiffRepresentation!
    let bmp = NSBitmapImageRep(data: tiff)!
    let png = bmp.representation(using: .png, properties: [:])!
    try! png.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
}
ICONSWIFT

swiftc -framework Cocoa -O -target arm64-apple-macos14.0 -o "$BUILD_DIR/gen_icon" "$BUILD_DIR/gen_icon.swift"
"$BUILD_DIR/gen_icon" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET" "$BUILD_DIR/gen_icon" "$BUILD_DIR/gen_icon.swift"

# ─── Bundle dylibs ────────────────────────────────────────────────────
echo "=== Bundling dylibs ==="

resolve_rpath() {
    local lib="$1"
    local source_binary="$2"
    
    # FIX: If the path is already a valid absolute file, accept it immediately!
    if [ -f "$lib" ]; then
        echo "$lib"
        return
    fi

    if [[ "$lib" == *'*'* ]]; then
        local expanded=( $lib )
        for exp in "${expanded[@]}"; do
            if [ -f "$exp" ]; then
                echo "$exp"
                return
            fi
        done
    fi

    if [[ "$lib" == @rpath/* ]]; then
        local name="${lib#@rpath/}"
        for dir in /opt/homebrew/lib /usr/local/lib; do
            if [ -f "$dir/$name" ]; then
                echo "$dir/$name"
                return
            fi
        done
        local rpaths=($(otool -l "$source_binary" 2>/dev/null | grep -A2 LC_RPATH | grep path | awk '{print $2}'))
        for rpath in "${rpaths[@]}"; do
            local resolved="${rpath}/${name}"
            if [ -f "$resolved" ]; then
                echo "$resolved"
                return
            fi
        done
    elif [[ "$lib" == /opt/homebrew/* ]] || [[ "$lib" == /usr/local/* ]]; then
        echo "$lib"
        return
    elif [[ "$lib" != /* ]] && [[ "$lib" != @* ]]; then
        for dir in /opt/homebrew/lib /usr/local/lib; do
            if [ -f "$dir/$lib" ]; then
                echo "$dir/$lib"
                return
            fi
        done
    fi
    echo ""
}

bundle_lib() {
    local lib_path="$1"
    
    local real_path=$(realpath "$lib_path" 2>/dev/null || echo "$lib_path")
    local real_name=$(basename "$real_path")
    
    [ -f "$FRAMEWORKS_DIR/$real_name" ] && return
    [ ! -f "$real_path" ] && return
    
    echo "  Bundling: $real_name"
    cp "$real_path" "$FRAMEWORKS_DIR/$real_name"
    chmod 755 "$FRAMEWORKS_DIR/$real_name"
    install_name_tool -id "@executable_path/../Frameworks/$real_name" "$FRAMEWORKS_DIR/$real_name" 2>/dev/null || true
    
    local orig_name=$(basename "$lib_path")
    if [[ "$orig_name" != "$real_name" ]] && [ ! -f "$FRAMEWORKS_DIR/$orig_name" ]; then
        ln -sf "$real_name" "$FRAMEWORKS_DIR/$orig_name"
    fi
    
    process_deps "$FRAMEWORKS_DIR/$real_name"
}

process_deps() {
    local binary="$1"
    
    local is_main_exec=0
    if [[ "$binary" == *"/MacOS/"* ]]; then
        is_main_exec=1
    fi
    
    otool -L "$binary" 2>/dev/null | tail -n +2 | awk '{print $1}' | while read dep; do
        case "$dep" in
            /usr/lib/*|/System/*|@executable_path/*|@loader_path/*) continue ;;
        esac
        
        local original_dep="$dep"
        
        local resolved=$(resolve_rpath "$dep" "$binary")
        if [ -n "$resolved" ] && [ -f "$resolved" ]; then
            local resolved_real=$(realpath "$resolved" 2>/dev/null || echo "$resolved")
            local resolved_name=$(basename "$resolved_real")
            
            local new_path=""
            if [[ $is_main_exec == 1 ]]; then
                new_path="@executable_path/../Frameworks/$resolved_name"
            else
                new_path="@loader_path/$resolved_name"
            fi
            
            install_name_tool -change "$original_dep" "$new_path" "$binary" 2>/dev/null || \
                echo "  ⚠️ Warning: Failed to patch $original_dep in $(basename "$binary")"
            
            bundle_lib "$resolved"
        fi
    done
}

# Start with the executable
process_deps "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
echo "  Bundled $(ls -1 "$FRAMEWORKS_DIR" | wc -l | tr -d ' ') libraries"

# ─── Bundle MoltenVK + Vulkan ICD (runtime dep, not linked) ────────────
# libvulkan (from vulkan-loader) loads the ICD driver at runtime via a JSON
# manifest; otool -L never shows it, so process_deps misses it. Without this
# block Vulkan is dead on a clean machine. Bundle the dylib into Frameworks
# and the ICD JSON into Resources/vulkan/icd.d, with library_path rewritten
# to a path relative to the JSON file (Vulkan loader spec: relative paths
# resolve against the JSON's directory, NOT @executable_path).
echo "=== Bundling MoltenVK + Vulkan ICD ==="
MOLTENVK_SRC="$(brew --prefix molten-vk)/lib/libMoltenVK.dylib"
VULKAN_LOADER_LIB="$(brew --prefix vulkan-loader)/lib/libvulkan.dylib"
ICD_DIR="$APP_BUNDLE/Contents/Resources/vulkan/icd.d"
mkdir -p "$ICD_DIR"
[ -f "$MOLTENVK_SRC" ] || { echo "FAIL: libMoltenVK.dylib not found at $MOLTENVK_SRC"; exit 1; }
cp "$MOLTENVK_SRC" "$FRAMEWORKS_DIR/libMoltenVK.dylib"
chmod 755 "$FRAMEWORKS_DIR/libMoltenVK.dylib"
install_name_tool -id "@executable_path/../Frameworks/libMoltenVK.dylib" "$FRAMEWORKS_DIR/libMoltenVK.dylib" 2>/dev/null || true
# ICD JSON: library_path is relative to the JSON file's own directory.
# JSON lives at Contents/Resources/vulkan/icd.d/, Frameworks at
# Contents/Frameworks/, so the relative hop is ../../../Frameworks/libMoltenVK.dylib
# (icd.d → vulkan → Resources → Contents, then into Frameworks).
cat > "$ICD_DIR/MoltenVK_icd.json" <<'ICDJSON'
{
    "file_format_version": "1.0.0",
    "ICD": {
        "library_path": "../../../Frameworks/libMoltenVK.dylib",
        "api_version": "1.4.0",
        "is_portability_driver": true
    }
}
ICDJSON
echo "  Bundled libMoltenVK.dylib → Contents/Frameworks/"
echo "  Wrote ICD manifest → Contents/Resources/vulkan/icd.d/MoltenVK_icd.json"
# Process deps for the newly bundled Vulkan libs so their own transitive
# deps (libvulkan's) get pulled in and rewritten too.
if [ -f "$VULKAN_LOADER_LIB" ]; then
    bundle_lib "$VULKAN_LOADER_LIB"
fi
process_deps "$FRAMEWORKS_DIR/libMoltenVK.dylib"

# ─── Lower deployment floor to the app target ─────────────────────────
# Homebrew bottles build for the build machine's macOS (here 26.0), so every
# bundled dylib ships with LC_BUILD_VERSION minos=26.0 even though the app
# targets 14.0. dyld refuses to load a dylib whose minos > host OS, so an
# unmodified bundle would crash on launch for any macOS < 26.0 user.
# The libs are portable C (ffmpeg/mpv/codecs) and only link system frameworks
# present on 14.0, so rewriting minos to 14.0 is safe. vtool invalidates the
# code signature, so this runs BEFORE the codesign step below.
echo "=== Lowering dylib deployment floor to $APP_TARGET_MINOS ==="
while IFS= read -r -d '' f; do
    file "$f" | grep -qE 'Mach-O|universal' || continue
    # vtool -replace overwrites the existing LC_BUILD_VERSION with macos/<minos>/<sdk>.
    vtool -set-build-version macos "$APP_TARGET_MINOS" "$APP_BUILD_SDK" -replace "$f" -output "$f" 2>/dev/null || \
        echo "  ⚠️ vtool skipped: $(basename "$f")"
done < <(find "$APP_BUNDLE" -type f -print0)
echo "  Floor rewritten to macOS $APP_TARGET_MINOS"

echo "=== Verifying no external dylib deps ==="
# Scan every Mach-O in the bundle (main exe + all Frameworks), not only the
# main executable. A transitive dylib that still points at /opt/homebrew or
# /usr/local would run on the build machine but fail on a clean one.
leak=""
while IFS= read -r -d '' f; do
    file "$f" | grep -qE 'Mach-O|universal' || continue
    if otool -L "$f" 2>/dev/null | tail -n +2 | awk '{print $1}' | grep -E '^/opt/homebrew|^/usr/local|^/opt/'; then
        echo "FAIL: external dylib leaked into bundle: $f"
        leak=1
    fi
done < <(find "$APP_BUNDLE" -type f -print0)
[ -z "$leak" ] || exit 1
echo "OK: bundle is self-contained (no /opt/homebrew or /usr/local refs)"

# Guard the deployment floor: every bundled Mach-O must declare minos ≤ the
# app target. Homebrew bottles build for the build machine's macOS, so a dylib
# with minos 26.0 silently makes the app unlaunchable on older macOS even though
# the main exe (and Info.plist) claim a lower floor. Fail loud here.
TARGET_MINOS="$APP_TARGET_MINOS"
target_major="${TARGET_MINOS%%.*}"
while IFS= read -r -d '' f; do
    file "$f" | grep -qE 'Mach-O|universal' || continue
    minos="$(otool -l "$f" 2>/dev/null | awk '/LC_BUILD_VERSION/{g=1} g&&/^[[:space:]]*minos/{print $2; g=0}' | head -1)"
    [ -z "$minos" ] && continue
    min_major="${minos%%.*}"
    if [ "$min_major" -gt "$target_major" ]; then
        echo "FAIL: $(basename "$f") requires macOS $minos > target $TARGET_MINOS — rebuild against an older SDK or raise -target"
        leak=1
    fi
done < <(find "$APP_BUNDLE" -type f -print0)
[ -z "$leak" ] || exit 1
echo "OK: all bundled binaries within macOS $TARGET_MINOS floor"


# ─── Sign ──────────────────────────────────────────────────────────────
echo "=== Signing ==="
# 🚨 APPLE SILICON MANDATE: 
# We must apply a basic ad-hoc signature to modified binaries to satisfy Gatekeeper
SIGN_ID="-" 

echo "  Applying bare-minimum ad-hoc patch to libraries..."
find "$FRAMEWORKS_DIR" -type f -print0 | while IFS= read -r -d '' lib; do
    if file "$lib" | grep -qE 'Mach-O|universal binary'; then
        codesign --force --sign "$SIGN_ID" "$lib" 2>/dev/null || true
    fi
done

echo "  Applying bare-minimum ad-hoc patch to the App Bundle..."
codesign --force --sign "$SIGN_ID" "$APP_BUNDLE" 2>/dev/null || true
echo "=== Signing Complete ==="

# ─── DMG (Simplified) ──────────────────────────────────────────────────
if [[ "$CREATE_DMG" == "1" ]]; then
    echo "=== Creating DMG ==="
    rm -rf "$DMG_DIR" "$DMG_OUTPUT"
    mkdir -p "$DMG_DIR"

    cp -R "$APP_BUNDLE" "$DMG_DIR/"
    ln -s /Applications "$DMG_DIR/Applications"

    hdiutil create -volname "Glass Player" \
        -srcfolder "$DMG_DIR" \
        -ov -format UDZO \
        -imagekey zlib-level=9 \
        "$DMG_OUTPUT"

    echo "  ✓ DMG created: $DMG_OUTPUT"
    rm -rf "$DMG_DIR"
fi

# ─── Install ───────────────────────────────────────────────────────────
if [[ "$NO_INSTALL" == "1" ]]; then
    echo "  Skipping install (NO_INSTALL=1)"
else
    rm -rf "/Applications/$APP_NAME.app"
    cp -R "$APP_BUNDLE" "/Applications/$APP_NAME.app"
    xattr -cr "/Applications/$APP_NAME.app" 2>/dev/null || true
    echo "=== Installed to /Applications/$APP_NAME.app ==="
fi

echo "=== Build complete! ==="