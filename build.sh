#!/bin/bash
# Builds the MacPocket helper into build/ and (first time only) the launcher app.
#   ./build.sh          build the helper
#   ./build.sh --app    also rebuild /Applications/MacPocket.app (you'll need to re-allow permissions)
#   ./build.sh --helper-only   never touch the app, even if it isn't where this looks (the menu's update)
set -euo pipefail
cd "$(dirname "$0")"

echo "▸ Building MacPocket helper…"
mkdir -p build
SWIFT_BUILD_ARGS=(-c release --package-path helper)
if [ -n "${SWIFT_BUILD_SYSTEM:-}" ]; then
  SWIFT_BUILD_ARGS=(--build-system "$SWIFT_BUILD_SYSTEM" "${SWIFT_BUILD_ARGS[@]}")
fi
if ! swift build "${SWIFT_BUILD_ARGS[@]}" > build/swift-build.log 2>&1; then
  # Swift 6.4's default swiftbuild (XCBuild) backend can fail with standalone Command Line Tools:
  # fall back to SwiftPM's native build system when available.
  if [ -z "${SWIFT_BUILD_SYSTEM:-}" ] && grep -qE "SessionFailedError|Could not initialize build system|Unknown error parsing property list" build/swift-build.log; then
    echo "  (retrying with SwiftPM native build system…)"
    SWIFT_BUILD_ARGS=(--build-system native -c release --package-path helper)
    if ! swift build "${SWIFT_BUILD_ARGS[@]}" > build/swift-build.log 2>&1; then
      grep -E "error" build/swift-build.log; echo "✗ Build failed"; exit 1
    fi
  else
    grep -E "error" build/swift-build.log; echo "✗ Build failed"; exit 1
  fi
fi
BIN="$(swift build "${SWIFT_BUILD_ARGS[@]}" --show-bin-path 2>/dev/null)/NanoHelper"
[ -x "$BIN" ] || { echo "Build failed"; exit 1; }
# The real binaries live in hidden .bin folders behind symlinks: Spotlight indexes neither, so searching
# "MacPocket" finds the app and not a bare executable (which opens in Terminal, without the app's permissions).
mkdir -p build/.bin
rm -f "build/MacPocket" "build/Duo Mac"
cp "$BIN" "build/.bin/MacPocket"
xattr -c "build/.bin/MacPocket" 2>/dev/null || true
codesign --force --sign - "build/.bin/MacPocket"
ln -s ".bin/MacPocket" "build/MacPocket"

# Built-in Tailscale (helper/tailnet, Go): optional, for a Mac without the Tailscale app.
if command -v go >/dev/null 2>&1; then
  echo "▸ Building built-in Tailscale…"
  TSAPP="build/MacPocket Tailscale.app"
  rm -rf "$TSAPP"; mkdir -p "$TSAPP/Contents/MacOS"
  if (cd helper/tailnet && GOTOOLCHAIN=auto go build -trimpath -o "../../$TSAPP/Contents/MacOS/macpocket-tailnet" .) > build/tailnet-build.log 2>&1; then
    cat > "$TSAPP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.macpocket.app.tailscale</string>
  <key>CFBundleName</key><string>MacPocket Tailscale</string>
  <key>CFBundleExecutable</key><string>macpocket-tailnet</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST
    xattr -cr "$TSAPP"; codesign --force --sign - --identifier com.macpocket.app.tailscale "$TSAPP" 2>/dev/null || true
  else
    echo "  (skipped: see build/tailnet-build.log)"
  fi
fi

if [ ! -f web/icon-mac.png ] || [ ! -d build/AppIcon.iconset ]; then
  echo "▸ Drawing icons…"
  swift tools/make-icons.swift "$PWD"
fi

# Install the helper + web app outside ~/Documents: macOS asks for permission before an app
# may read files in Documents, and would block the helper on that prompt.
INSTALL="$HOME/Library/Application Support/MacPocket"
echo "▸ Installing to $INSTALL"
mkdir -p "$INSTALL/.bin"
cp "build/.bin/MacPocket" "$INSTALL/.bin/MacPocket.new"
mv -f "$INSTALL/.bin/MacPocket.new" "$INSTALL/.bin/MacPocket"
if [ -x "build/MacPocket Tailscale.app/Contents/MacOS/macpocket-tailnet" ]; then
  rm -rf "$INSTALL/MacPocket Tailscale.app.new"
  cp -R "build/MacPocket Tailscale.app" "$INSTALL/MacPocket Tailscale.app.new"
  rm -rf "$INSTALL/MacPocket Tailscale.app"
  mv "$INSTALL/MacPocket Tailscale.app.new" "$INSTALL/MacPocket Tailscale.app"
fi
[ -L "$INSTALL/MacPocket" ] || { rm -f "$INSTALL/MacPocket"; ln -s ".bin/MacPocket" "$INSTALL/MacPocket"; }
rsync -a --delete --exclude downloads/ web/ "$INSTALL/web/"
# The MacPocket Microphone driver: installed into the system by MacPocket itself (Settings › General),
# which asks for an administrator password.
./tools/make-driver.sh >/dev/null
rsync -a --delete build/MacPocketMicrophone.driver/ "$INSTALL/MacPocketMicrophone.driver/"

APP="/Applications/MacPocket.app"
# Without admin rights /Applications isn't writable: use ~/Applications (Spotlight lists apps there too).
if [ ! -d "$APP" ] && [ ! -w /Applications ]; then
  APP="$HOME/Applications/MacPocket.app"
  mkdir -p "$HOME/Applications"
fi
export MACPOCKET_APP="$APP"
if [ "${1:-}" != "--helper-only" ] && { [ ! -d "$APP" ] || [ "${1:-}" = "--app" ]; }; then
  ./tools/make-app.sh
  # macOS's permissions are for the app as it was: their switches would still look on, and do nothing.
  for service in ScreenCapture Accessibility; do tccutil reset "$service" com.macpocket.app >/dev/null 2>&1 || true; done
fi

# The commit this is, for "Check for Updates…" (Updater.swift). Last, so an install that failed halfway still
# counts as the old version. Without Git (a downloaded zip) there's nothing to go by: no file.
rm -f build/version.txt
if [ -e .git ] && git rev-parse HEAD > build/version.txt 2>/dev/null; then
  cp build/version.txt "$INSTALL/version.txt"
else
  rm -f build/version.txt "$INSTALL/version.txt"
fi
echo "✓ Done. Open MacPocket from Applications (or Spotlight)."
