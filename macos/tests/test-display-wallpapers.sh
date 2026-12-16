#!/usr/bin/env bash
set -euo pipefail

tests="$(cd "$(dirname "$0")" && pwd)"
sources="$tests/../LivingAsciiWallpaper"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/display-wallpapers.XXXXXXXX")"
trap 'rm -rf "$temporary"' EXIT

xcrun -sdk macosx metal -O2 -c "$sources/Shaders.metal" -o "$temporary/Wallpaper.air"
xcrun -sdk macosx metallib "$temporary/Wallpaper.air" -o "$temporary/Wallpaper.metallib"
swiftc -swift-version 5 -lcompression \
    "$sources"/{Models,GlyphData,CacheStore,MetalBaker,MetalPlayer,WallpaperWindow,DisplayWallpapers,WallpaperLoop}.swift \
    "$tests/DisplayWallpaperTests.swift" -o "$temporary/DisplayWallpaperTests"
mkdir -p "$temporary/home/Library/Caches"
CFFIXED_USER_HOME="$temporary/home" HOME="$temporary/home" \
    "$temporary/DisplayWallpaperTests" "$temporary/Wallpaper.metallib" "$temporary"
