#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Builds the injectable hotd0g photo-upload dylib (iOS arm64).
# Run on macOS with Xcode: bash scripts/build-photo-dylib.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -d "$SCRIPT_DIR/../inject/photo-upload" ] && [ -d "$SCRIPT_DIR/../Sources/Photos" ]; then
  ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
  MODULE_DIR="$ROOT/inject/photo-upload"
  SHIM_DIR="$ROOT/Sources/Photos"
elif [ -d "$SCRIPT_DIR/photo-upload" ]; then
  ROOT="$SCRIPT_DIR"
  MODULE_DIR="$ROOT/photo-upload"
  SHIM_DIR="$ROOT/photo-upload"
else
  echo "error: photo-upload module not found next to this script" >&2
  exit 1
fi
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
  -I "$SHIM_DIR" -I "$MODULE_DIR" \
  "$SHIM_DIR/Hotd0gShim.m" \
  "$MODULE_DIR"/HGPhoto*.m \
  -o "$OUT"

if command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - --timestamp=none "$OUT"
fi
echo "Built $OUT"
