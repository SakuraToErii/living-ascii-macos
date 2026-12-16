#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SRC_DIR="${SCRIPT_DIR}/LivingAsciiWallpaper"
BUILD_DIR="${SCRIPT_DIR}/build"
APP_DIR="${BUILD_DIR}/LivingAsciiWallpaper.app"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

echo "==> Compiling Metal shaders..."
AIR_PATH="${BUILD_DIR}/Shaders.air"
METALLIB_PATH="${RESOURCES_DIR}/default.metallib"
xcrun -sdk macosx metal -O2 -Wall -Wextra -c "${SRC_DIR}/Shaders.metal" -o "${AIR_PATH}"
xcrun -sdk macosx metallib "${AIR_PATH}" -o "${METALLIB_PATH}"
rm -f "${AIR_PATH}"

echo "==> Compiling Swift sources..."
SWIFT_FILES=(
  "${SRC_DIR}/Models.swift"
  "${SRC_DIR}/GlyphData.swift"
  "${SRC_DIR}/CacheStore.swift"
  "${SRC_DIR}/MetalBaker.swift"
  "${SRC_DIR}/MetalPlayer.swift"
  "${SRC_DIR}/VisibleArea.swift"
  "${SRC_DIR}/OcclusionMonitor.swift"
  "${SRC_DIR}/WallpaperWindow.swift"
  "${SRC_DIR}/DisplayWallpapers.swift"
  "${SRC_DIR}/WallpaperLoop.swift"
  "${SRC_DIR}/DisplayPacer.swift"
  "${SRC_DIR}/AppDelegate.swift"
  "${SRC_DIR}/main.swift"
)

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
swiftc -O -whole-module-optimization \
  -swift-version 5 \
  -target arm64-apple-macos13.0 \
  -sdk "${SDK_PATH}" \
  -framework AppKit \
  -framework Metal \
  -framework MetalKit \
  -framework QuartzCore \
  -framework CoreVideo \
  -framework CoreGraphics \
  -framework CoreText \
  -framework ImageIO \
  -framework UniformTypeIdentifiers \
  -lcompression \
  "${SWIFT_FILES[@]}" \
  -o "${MACOS_DIR}/LivingAsciiWallpaper"

echo "==> Assembling app bundle..."
cp -p "${REPO_ROOT}/examples/grass.png" "${RESOURCES_DIR}/grass.png"

cat > "${CONTENTS_DIR}/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>LivingAsciiWallpaper</string>
    <key>CFBundleIdentifier</key>
    <string>com.livingascii.wallpaper</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>LivingAsciiWallpaper</string>
    <key>CFBundleDisplayName</key>
    <string>动态 ASCII 壁纸</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

if command -v codesign >/dev/null 2>&1; then
  codesign --force --deep --sign - "${APP_DIR}" >/dev/null 2>&1 || true
fi

echo "==> Built ${APP_DIR}"
