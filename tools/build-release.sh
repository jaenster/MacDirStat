#!/bin/bash
# Builds a distributable MacDirStat.app and zips it.
#
# Apple Silicon only. macOS 26 is the last release to run on Intel at all, and
# this needs macOS 12+ regardless, so a universal binary would be weight for a
# machine that is on its way out. `zig build -Dtarget=x86_64-macos` still works
# if anyone wants one.
#
# Must run on macOS: Zig ships only libSystem for Darwin, and AppKit lives in
# Apple's SDK, which cannot be redistributed to a Linux runner.
#
#   tools/build-release.sh 0.1.0

set -euo pipefail

version="${1:-dev}"
out="dist"
app="$out/MacDirStat.app"

rm -rf "$out"
mkdir -p "$out"

zig build -Doptimize=ReleaseSafe -Dtarget=aarch64-macos --prefix "$out/staging"
cp -R "$out/staging/MacDirStat.app" "$app"
rm -rf "$out/staging"

# `zig build` already ad-hoc signs, but copying can disturb the seal, so sign
# the tree that actually ships.
codesign --force --sign - "$app"
codesign --verify --strict "$app"

# ditto, not zip: it preserves the bundle's symlinks and extended attributes,
# which a plain zip flattens and Gatekeeper then rejects.
archive="$out/MacDirStat-$version-macos-arm64.zip"
ditto -c -k --keepParent "$app" "$archive"

printf '\n%s\n' "$archive"
printf '  %s\n' "$(file "$app/Contents/MacOS/macdirstat" | cut -d: -f2-)"
printf '  %s\n' "$(du -h "$archive" | cut -f1) archived"
shasum -a 256 "$archive" | awk '{printf "  sha256 %s\n", $1}'
