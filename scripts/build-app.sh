#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
ARM_SCRATCH="$PROJECT_DIR/.build/lockgate-arm64"
INTEL_SCRATCH="$PROJECT_DIR/.build/lockgate-x86_64"
# 应用包里的 Sparkle.framework 放在 Contents/Frameworks，可执行文件需要这个搜索路径。
RPATH_FLAGS=(-Xlinker -rpath -Xlinker @executable_path/../Frameworks)
swift build -c release --disable-sandbox --disable-index-store --triple arm64-apple-macosx --scratch-path "$ARM_SCRATCH" "${RPATH_FLAGS[@]}"
swift build -c release --disable-sandbox --disable-index-store --triple x86_64-apple-macosx --scratch-path "$INTEL_SCRATCH" "${RPATH_FLAGS[@]}"
# 产物目录随 SwiftPM 版本不同（out/Products/Release 或 <triple>/release），直接向 SwiftPM 查询。
ARM_DIR="$(swift build -c release --triple arm64-apple-macosx --scratch-path "$ARM_SCRATCH" --show-bin-path)"
INTEL_DIR="$(swift build -c release --triple x86_64-apple-macosx --scratch-path "$INTEL_SCRATCH" --show-bin-path)"
APP_DIR="$PROJECT_DIR/dist/Lockgate.app"
mkdir -p "$PROJECT_DIR/dist"
STAGING_DIR="$(mktemp -d "$PROJECT_DIR/dist/.lockgate-build.XXXXXX")"
trap 'rm -rf "$STAGING_DIR"' EXIT
STAGED_APP="$STAGING_DIR/Lockgate.app"
mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources" "$STAGED_APP/Contents/Frameworks"
lipo -create "$ARM_DIR/Lockgate" "$INTEL_DIR/Lockgate" -output "$STAGED_APP/Contents/MacOS/Lockgate"
cp packaging/Info.plist "$STAGED_APP/Contents/Info.plist"
SPARKLE_DIR="$ARM_SCRATCH/artifacts/sparkle/Sparkle"
ditto "$SPARKLE_DIR/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$STAGED_APP/Contents/Frameworks/Sparkle.framework"
cp "$SPARKLE_DIR/LICENSE" "$STAGED_APP/Contents/Resources/Sparkle-LICENSE.txt"
swiftc scripts/make-icon.swift -o "$PROJECT_DIR/.build/lockgate-icon-builder"
"$PROJECT_DIR/.build/lockgate-icon-builder" "$PROJECT_DIR/.build/Lockgate.iconset"
iconutil -c icns "$PROJECT_DIR/.build/Lockgate.iconset" -o "$STAGED_APP/Contents/Resources/LockgateSafe.icns"
cp "$PROJECT_DIR/.build/Lockgate.iconset/icon_256x256@2x.png" "$STAGED_APP/Contents/Resources/LockgateMascot.png"
cp "$PROJECT_DIR/.build/Lockgate.iconset/icon_512x512@2x.png" "$PROJECT_DIR/dist/lockgate-icon-preview.png"
chmod 755 "$STAGED_APP/Contents/MacOS/Lockgate"
if [ "${LOCKGATE_WITH_FILTER:-0}" = "1" ]; then
    python3 scripts/package-filter.py "$STAGED_APP"
else
    # 不用 --deep：Sparkle 内部的安装程序保留它自己的签名和授权，这里只签外层应用。
    codesign --force --sign - "$STAGED_APP"
fi
codesign --verify --deep --strict "$STAGED_APP"
if [ -e "$APP_DIR" ]; then
    mv "$APP_DIR" "$STAGING_DIR/previous.app"
fi
if ! mv "$STAGED_APP" "$APP_DIR"; then
    if [ -e "$STAGING_DIR/previous.app" ]; then
        mv "$STAGING_DIR/previous.app" "$APP_DIR"
    fi
    exit 1
fi
printf 'Built: %s\n' "$APP_DIR"
