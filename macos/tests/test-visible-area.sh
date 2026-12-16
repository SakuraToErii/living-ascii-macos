#!/usr/bin/env bash
set -euo pipefail

tests="$(cd "$(dirname "$0")" && pwd)"
sources="$tests/../LivingAsciiWallpaper"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/visible-area.XXXXXXXX")"
trap 'rm -rf "$temporary"' EXIT

xcrun -sdk macosx metal -O2 -c "$sources/Shaders.metal" -o "$temporary/Wallpaper.air"
xcrun -sdk macosx metallib "$temporary/Wallpaper.air" -o "$temporary/Wallpaper.metallib"
swiftc -swift-version 5 -lcompression \
    "$sources"/{Models,GlyphData,CacheStore,MetalPlayer,VisibleArea}.swift \
    "$tests/VisibleAreaTests.swift" -o "$temporary/VisibleAreaTests"
"$temporary/VisibleAreaTests" "$temporary/Wallpaper.metallib"
