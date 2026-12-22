#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Builds the injectable hotd0g photo-upload dylib (iOS arm64).
# Run on macOS with Xcode: bash scripts/build-photo-dylib.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

OUT_DIR="${1:-$ROOT/dist}"
mkdir -p "$OUT_DIR"
OUT="$OUT_DIR/libHongguoPhoto.dylib"
SDK="$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)"
if [ -z "$SDK" ]; then
  echo "error: Xcode iOS SDK not found (run on macOS)" >&2
  exit 1
fi

xcrun --sdk iphoneos clang \
  -arch arm64 \
  -miphoneos-version-min=15.0 \
  -isysroot "$SDK" \
  -dynamiclib \
  -fobjc-arc -fblocks \
  -O2 -fvisibility=hidden \
  -install_name "@executable_path/Frameworks/libHongguoPhoto.dylib" \
  -framework Foundation -framework UIKit \
  -I "$ROOT/Sources/Photos" -I "$ROOT/inject/photo-upload" \
  "$ROOT/Sources/Photos/Hotd0gShim.m" \
  "$ROOT"/inject/photo-upload/*.m \
  -o "$OUT"

if command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - --timestamp=none "$OUT"
fi
echo "Built $OUT"
