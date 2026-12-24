#!/bin/bash
# Builds build/MacPocketMicrophone.driver, the virtual microphone (see driver/DuoMacMicrophone.c).
# Installing it needs administrator rights; MacPocket's Settings › General installs it.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="build/MacPocketMicrophone.driver"
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS"
cp driver/Info.plist "$OUT/Contents/Info.plist"
xcrun --sdk macosx clang -isysroot "$(xcrun --sdk macosx --show-sdk-path)" -O2 -Wall -Wextra -mmacosx-version-min=14.0 -bundle \
  -framework CoreAudio -framework CoreFoundation \
  -o "$OUT/Contents/MacOS/MacPocketMicrophone" driver/DuoMacMicrophone.c
codesign --force --sign - "$OUT" >/dev/null
echo "✓ Built $OUT"
