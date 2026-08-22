#!/bin/zsh
set -e

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$PROJECT_DIR/build"

# Always ensure the test runner is compiled and up-to-date
if [[ ! -f "$PROJECT_DIR/build/test_ai_metal_pipeline" ]] || [[ "$1" == "--rebuild" ]]; then
    echo "=== Compiling Autonomous AI & Metal Stream Analyzer ==="
    swiftc -module-cache-path "$PROJECT_DIR/build/module-cache" \
           -I /opt/homebrew/include -L /opt/homebrew/lib -lmpv \
           -Xlinker -rpath -Xlinker /opt/homebrew/lib \
           -Xlinker -rpath -Xlinker /opt/homebrew/opt/ffmpeg/lib \
           -Xlinker -rpath -Xlinker "/Applications/Glass Player.app/Contents/Frameworks" \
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
    echo "  ✓ Compiled to $PROJECT_DIR/build/test_ai_metal_pipeline"
fi

# Execute the test binary
exec "$PROJECT_DIR/build/test_ai_metal_pipeline"
