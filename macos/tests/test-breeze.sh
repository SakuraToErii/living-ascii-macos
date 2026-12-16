#!/usr/bin/env bash
set -euo pipefail

tests="$(cd "$(dirname "$0")" && pwd)"
sources="$tests/../LivingAsciiWallpaper"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/breeze.XXXXXXXX")"
trap 'rm -rf "$temporary"' EXIT

xcrun -sdk macosx metal -O2 -c "$sources/Shaders.metal" -o "$temporary/Wallpaper.air"
xcrun -sdk macosx metallib "$temporary/Wallpaper.air" -o "$temporary/Wallpaper.metallib"
swiftc -swift-version 5 -lcompression \
    "$sources"/{Models,GlyphData,CacheStore,MetalBaker,MetalPlayer}.swift \
    "$tests/BreezeTests.swift" -o "$temporary/BreezeTests"
"$temporary/BreezeTests" "$temporary/Wallpaper.metallib" "$tests/../../examples/grass.png"
