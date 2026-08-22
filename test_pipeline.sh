#!/bin/zsh
set -e

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$PROJECT_DIR/build"

# Locate Glass Player bundled frameworks
APP_BUNDLE="/Applications/Glass Player.app"
if [[ ! -d "$APP_BUNDLE" ]]; then
    APP_BUNDLE="$PROJECT_DIR/build/macos/optimized/Glass Player.app"
fi

if [[ ! -d "$APP_BUNDLE" ]]; then
    echo "=== Glass Player.app not found. Building self-contained bundle first... ==="
    "$PROJECT_DIR/build.sh"
fi

FRAMEWORKS_DIR="$APP_BUNDLE/Contents/Frameworks"
if [[ ! -d "$FRAMEWORKS_DIR" ]]; then
    echo "❌ ERROR: Frameworks directory not found in $APP_BUNDLE"
    exit 1
fi

ln -sf libmpv.2.dylib "$FRAMEWORKS_DIR/libmpv.dylib" 2>/dev/null || true

# Strictly enforce ONLY Glass Player bundled frameworks (No Homebrew dylibs)
export DYLD_LIBRARY_PATH="$FRAMEWORKS_DIR"
export DYLD_FALLBACK_LIBRARY_PATH="$FRAMEWORKS_DIR"

if [[ ! -f "$PROJECT_DIR/build/test_ai_metal_pipeline" ]] || [[ "$1" == "--rebuild" ]]; then
    echo "=== Compiling Autonomous AI & Metal Stream Analyzer (Using ONLY Glass Player Bundled Binaries) ==="
    swiftc -module-cache-path "$PROJECT_DIR/build/module-cache" \
           -Xcc -DGL_SILENCE_DEPRECATION \
           -I /opt/homebrew/include \
           -L "$FRAMEWORKS_DIR" \
           -lmpv \
           -Xlinker -rpath -Xlinker "$FRAMEWORKS_DIR" \
           -framework Cocoa -framework Metal -framework MetalFX \
           -framework OpenGL -framework QuartzCore -framework CoreVideo \
           -framework IOKit -framework IOSurface -framework AVFoundation \
           -framework CoreAudio -framework Accelerate \
           -import-objc-header "$PROJECT_DIR/BridgingHeader.h" \
           -target arm64-apple-macos14.0 \
           "$PROJECT_DIR"/Sources/AppDelegate.swift \
           "$PROJECT_DIR"/Sources/MPVController.swift \
           "$PROJECT_DIR"/Sources/PlayerWindow.swift \
           "$PROJECT_DIR"/Sources/RcloneBrowser.swift \
           "$PROJECT_DIR"/Sources/SettingsWindow.swift \
           "$PROJECT_DIR"/Sources/ThumbnailController.swift \
           "$PROJECT_DIR"/Sources/UniversalSilicon.swift \
           "$PROJECT_DIR"/Sources/VideoView.swift \
           "$PROJECT_DIR"/Sources/ViewLayer.swift \
           "$PROJECT_DIR"/Sources/WelcomeWindow.swift \
           "$PROJECT_DIR/scripts/test_ai_metal_pipeline.swift" \
           -o "$PROJECT_DIR/build/test_ai_metal_pipeline"
    echo "  ✓ Compiled to $PROJECT_DIR/build/test_ai_metal_pipeline (100% Glass Player bundled frameworks)"
fi

exec "$PROJECT_DIR/build/test_ai_metal_pipeline"
