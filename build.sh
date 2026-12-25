#!/bin/bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_APP="${1:-$DIR/dist/LogoTube.app}"
BUILD_TMP="$DIR/.build"

mkdir -p "$BUILD_TMP" "$OUT_APP/Contents/MacOS" "$OUT_APP/Contents/Resources"

echo "[1/4] Generating AppIcon.icns..."
clang -O2 -fobjc-arc -framework Cocoa -o "$BUILD_TMP/gen_icon" "$DIR/gen_icon.m"
"$BUILD_TMP/gen_icon" "$BUILD_TMP/AppIcon.iconset"
python3 - "$BUILD_TMP/AppIcon.iconset" "$OUT_APP/Contents/Resources/AppIcon.icns" <<'PY'
import os, struct, sys
src, dst = sys.argv[1], sys.argv[2]
mapping = [
    (b"icp4", "icon_16x16.png"),
    (b"ic11", "icon_16x16@2x.png"),
    (b"icp5", "icon_32x32.png"),
    (b"ic12", "icon_32x32@2x.png"),
    (b"ic07", "icon_128x128.png"),
    (b"ic13", "icon_128x128@2x.png"),
    (b"ic08", "icon_256x256.png"),
    (b"ic14", "icon_256x256@2x.png"),
    (b"ic09", "icon_512x512.png"),
    (b"ic10", "icon_512x512@2x.png"),
]
chunks = bytearray()
for tag, fname in mapping:
    data = open(os.path.join(src, fname), "rb").read()
    chunks += tag + struct.pack(">I", len(data) + 8) + data
with open(dst, "wb") as f:
    f.write(b"icns" + struct.pack(">I", len(chunks) + 8) + chunks)
PY

echo "[2/4] Compiling LogoTube native binary..."
clang -O2 -Wall -Wextra -fobjc-arc \
    -framework Cocoa \
    -framework IOKit \
    -framework AudioToolbox \
    -framework CoreAudio \
    -framework CoreGraphics \
    -o "$OUT_APP/Contents/MacOS/LogoTube" \
    "$DIR/LogoTubeApp.m" \
    "$DIR/fluorescent_audio.c"

echo "[3/4] Installing Info.plist..."
cp "$DIR/Info.plist" "$OUT_APP/Contents/Info.plist"

echo "[4/4] Ad-hoc code signing..."
codesign --force --deep --sign - "$OUT_APP"

rm -rf "$BUILD_TMP"
echo "✅ Built: $OUT_APP"
