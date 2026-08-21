#!/bin/bash
set -e

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$PROJECT_DIR/build"
FRAMEWORKS_DIR="/Applications/Glass Player.app/Contents/Frameworks"

if [ ! -d "$FRAMEWORKS_DIR" ]; then
    FRAMEWORKS_DIR="$BUILD_DIR/macos/optimized/Glass Player.app/Contents/Frameworks"
fi

mkdir -p "$BUILD_DIR/module-cache"

# Pre-generate synthetic 720p 24fps test video instantly if missing
TEST_VIDEO="/tmp/glass_player_test_720p.mp4"
if [ ! -f "$TEST_VIDEO" ]; then
    FFMPEG_BIN="/opt/homebrew/bin/ffmpeg"
    if [ ! -x "$FFMPEG_BIN" ]; then
        FFMPEG_BIN="$(which ffmpeg || true)"
    fi
    if [ -x "$FFMPEG_BIN" ]; then
        "$FFMPEG_BIN" -y -nostdin -f lavfi -i testsrc=size=1280x720:rate=24 -frames:v 24 -c:v libx264 -preset ultrafast -pix_fmt yuv420p "$TEST_VIDEO" >/dev/null 2>&1 || true
    fi
fi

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
exec env DYLD_LIBRARY_PATH="$FRAMEWORKS_DIR" "$BUILD_DIR/test_app_video_features"
