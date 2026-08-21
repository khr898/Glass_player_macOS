#!/bin/bash
set -e

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$PROJECT_DIR/build"
FRAMEWORKS_DIR="$BUILD_DIR/macos/optimized/Glass Player.app/Contents/Frameworks"

# Fallback to /Applications if local build directory not yet populated
if [ ! -d "$FRAMEWORKS_DIR" ]; then
    FRAMEWORKS_DIR="/Applications/Glass Player.app/Contents/Frameworks"
fi

mkdir -p "$BUILD_DIR/module-cache"

echo "=== Compiling Video Features Test Suite ==="
swiftc -module-cache-path "$BUILD_DIR/module-cache" \
    -framework Metal -framework MetalFX -framework CoreGraphics -framework QuartzCore \
    -I /opt/homebrew/include -L /opt/homebrew/lib -lmpv \
    -import-objc-header "$PROJECT_DIR/BridgingHeader.h" \
    -target arm64-apple-macos14.0 \
    -o "$BUILD_DIR/test_app_video_features" \
    "$PROJECT_DIR/Sources/UniversalSilicon.swift" \
    "$PROJECT_DIR/Sources/MPVController.swift" \
    "$PROJECT_DIR/scripts/test_app_video_features.swift"

echo "=== Running Video Features Test Suite ==="
DYLD_LIBRARY_PATH="$FRAMEWORKS_DIR:/opt/homebrew/lib" "$BUILD_DIR/test_app_video_features"
