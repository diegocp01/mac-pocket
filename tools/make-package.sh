#!/bin/bash
# Packs a ready-built MacPocket into build/MacPocket Installer.zip, for a Mac without Git or Xcode:
# copy the zip over (AirDrop, USB stick), unzip it, and run Install MacPocket.command.
# Apple silicon only, like the build itself.
#   tools/make-package.sh              rebuild with ./build.sh first, then pack
#   tools/make-package.sh --skip-build pack existing build/ artifacts without rebuilding
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "${1:-}" != "--skip-build" ]; then
  ./build.sh >/dev/null
fi

STAGE="build/package/MacPocket Installer"
rm -rf build/package
mkdir -p "$STAGE/payload"
cp "build/.bin/MacPocket" "$STAGE/payload/MacPocket"
[ ! -f build/version.txt ] || cp build/version.txt "$STAGE/payload/version.txt"
rsync -a --exclude downloads/ web/ "$STAGE/payload/web/"
rsync -a build/MacPocketMicrophone.driver/ "$STAGE/payload/MacPocketMicrophone.driver/"
# No NanoHelperPath in the packaged app: it would be this Mac's build folder (and its owner's name).
MACPOCKET_APP="$PWD/$STAGE/payload/MacPocket.app" DUO_MAC_HELPER_PATH= ./tools/make-app.sh >/dev/null

cat > "$STAGE/Install MacPocket.command" <<'SH'
#!/bin/bash
# Installs MacPocket from this folder. If double-clicking is blocked, open Terminal, type "bash "
# (with the space), drag this file into the window and press Return.
set -euo pipefail
cd "$(dirname "$0")"
[ "$(uname -m)" = arm64 ] || { echo "MacPocket needs a Mac with Apple silicon."; exit 1; }
# Copied over AirDrop or downloaded, the files carry a quarantine mark that stops them opening.
xattr -cr payload 2>/dev/null || true

INSTALL="$HOME/Library/Application Support/MacPocket"
echo "▸ Installing to $INSTALL"
mkdir -p "$INSTALL/.bin"
cp "payload/MacPocket" "$INSTALL/.bin/MacPocket.new"
mv -f "$INSTALL/.bin/MacPocket.new" "$INSTALL/.bin/MacPocket"
[ -L "$INSTALL/MacPocket" ] || { rm -f "$INSTALL/MacPocket"; ln -s ".bin/MacPocket" "$INSTALL/MacPocket"; }
rsync -a --delete payload/web/ "$INSTALL/web/"
rsync -a --delete payload/MacPocketMicrophone.driver/ "$INSTALL/MacPocketMicrophone.driver/"
# The version, for "Check for Updates…" in the menu.
if [ -f payload/version.txt ]; then cp payload/version.txt "$INSTALL/version.txt"; else rm -f "$INSTALL/version.txt"; fi

APP="/Applications/MacPocket.app"
[ -d "$APP" ] || [ -w /Applications ] || { APP="$HOME/Applications/MacPocket.app"; mkdir -p "$HOME/Applications"; }
# An app that's already there keeps its permissions: only the helper and web app are updated.
[ -d "$APP" ] || ditto "payload/MacPocket.app" "$APP"

if pgrep -x "MacPocket" >/dev/null; then
  pkill -x "MacPocket" || true
  sleep 2
fi
open -a "$APP"
echo "✓ Done. The MacPocket setup guide opens on this Mac."
SH
chmod +x "$STAGE/Install MacPocket.command"

rm -f "build/MacPocket Installer.zip"
ditto -c -k --keepParent "$STAGE" "build/MacPocket Installer.zip"
echo "✓ build/MacPocket Installer.zip"
