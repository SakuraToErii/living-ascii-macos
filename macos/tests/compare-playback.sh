#!/usr/bin/env bash
set -euo pipefail

# Pass the macos folders of two built checkouts.
original="${1:?Pass the original macos folder}"
candidate="${2:-$(cd "$(dirname "$0")/.." && pwd)}"
tests="$(cd "$(dirname "$0")" && pwd)"
image="$tests/../../examples/grass.png"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/living-ascii.XXXXXXXX")"
trap 'rm -rf "$temporary"' EXIT
application=build/LivingAsciiWallpaper.app/Contents

compile_reader() {
    swiftc -swift-version 5 -lcompression \
        "$1/LivingAsciiWallpaper"/{Models,GlyphData,CacheStore,MetalPlayer}.swift \
        "$tests/PlaybackHashes.swift" -o "$temporary/$2"
}

compile_reader "$original" original
compile_reader "$candidate" candidate

compare_frames() {
    local width="$1" height="$2" scale="$3" effect="$4"
    # Both renderers must see the same packed cells, including the same rounding at bake time.
    "$original/$application/MacOS/LivingAsciiWallpaper" --self-test "$image" "$temporary/frames" \
        --width "$width" --height "$height" --scale "$scale" --effect "$effect" --fps 60 --frames 24 >/dev/null
    local input=("$temporary/frames/selftest.lacache" "$width" "$height" "$scale")
    "$temporary/original" "$original/$application/Resources/default.metallib" "${input[@]}" >"$temporary/old"
    "$temporary/candidate" "$candidate/$application/Resources/default.metallib" "${input[@]}" >"$temporary/new"
    diff -u "$temporary/old" "$temporary/new"
    echo "${width}x${height} scale=$scale effect=$effect matched $(wc -l < "$temporary/new") frames"
}

compare_frames 3840 2160 2 breeze
compare_frames 2160 3840 2 breeze
for scale in 1 2 3 4; do
    compare_frames 958 538 "$scale" grass
done
