#!/bin/bash
# Builds dist/GalaxyConnect-<arch>.AppImage (Linux only) from the galaxy-connect product.
# The Swift runtime libraries go inside; GTK 4, D-Bus and gtk4-layer-shell come from the system.
# appimagetool and the AppImage runtime are downloaded at pinned versions and checked by SHA-256.
# The Swift libraries need the build machine's glibc or newer: build on the oldest distribution to
# support (CI uses Ubuntu 24.04, glibc 2.39).
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "build-appimage.sh: $*" >&2; exit 1; }

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64)  TOOL_SHA=ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0
           RUNTIME_SHA=2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d ;;
  aarch64) TOOL_SHA=f0837e7448a0c1e4e650a93bb3e85802546e60654ef287576f46c71c126a9158
           RUNTIME_SHA=00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444 ;;
  *) fail "unsupported architecture $ARCH" ;;
esac
TOOL_URL="https://github.com/AppImage/appimagetool/releases/download/1.9.1/appimagetool-$ARCH.AppImage"
RUNTIME_URL="https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-$ARCH"

# The executable looks for the Swift libraries next to it first, in usr/lib.
swift build -c release --product galaxy-connect -Xlinker -rpath -Xlinker '$ORIGIN/../lib'
BIN="$(swift build -c release --show-bin-path)/galaxy-connect"

APPDIR=".build/GalaxyConnect.AppDir"
rm -rf "$APPDIR"
# The desktop entry and icon are named after the GTK app ID (App.swift): desktops match windows and
# notifications to <app ID>.desktop. AppImageLauncher reads them from usr/share.
ID=io.github.mineraleyt.galaxyconnect
mkdir -p "$APPDIR/usr/bin" "$APPDIR/usr/lib" "$APPDIR/usr/share/applications" "$APPDIR/usr/share/icons/hicolor/256x256/apps"
cp "$BIN" "$APPDIR/usr/bin/galaxy-connect"
ln -s usr/bin/galaxy-connect "$APPDIR/AppRun"
cp Resources/AppIcon-256.png "$APPDIR/usr/share/icons/hicolor/256x256/apps/$ID.png"
ln -s "usr/share/icons/hicolor/256x256/apps/$ID.png" "$APPDIR/$ID.png"
cat > "$APPDIR/usr/share/applications/$ID.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Galaxy Connect
Comment=Connect this computer to your Samsung Galaxy phone
Exec=galaxy-connect
Icon=$ID
StartupWMClass=$ID
Categories=Utility;
Terminal=false
EOF
ln -s "usr/share/applications/$ID.desktop" "$APPDIR/$ID.desktop"

# The Swift runtime: whatever the executable links from the toolchain (stdlib, Foundation, dispatch, ICU).
# System libraries (GTK and the rest) are not checked: the user's system provides them.
SWIFT_RE='lib(swift|Foundation|_Foundation|dispatch|BlocksRuntime)[^/ ]*\.so'
MISSING="$(ldd "$BIN" | grep -E "$SWIFT_RE.* not found" || true)"
[ -z "$MISSING" ] || fail "Swift libraries not found: $MISSING"
SWIFT_LIBS="$(ldd "$BIN" | awk '$3 ~ /^\// { print $3 }' | grep -E "/$SWIFT_RE" || true)"
[ -n "$SWIFT_LIBS" ] || fail "no Swift runtime libraries found in ldd output"
echo "$SWIFT_LIBS" | xargs -I{} cp -L {} "$APPDIR/usr/lib/"

TOOLS=".build/appimage-tools"
mkdir -p "$TOOLS"
fetch() { # url sha256 file
  if ! echo "$2  $3" | sha256sum -c --status - 2>/dev/null; then
    curl -fsSL -o "$3" "$1"
    echo "$2  $3" | sha256sum -c - || { rm -f "$3"; fail "checksum mismatch for $1"; }
  fi
}
fetch "$TOOL_URL" "$TOOL_SHA" "$TOOLS/appimagetool"
fetch "$RUNTIME_URL" "$RUNTIME_SHA" "$TOOLS/runtime"
chmod +x "$TOOLS/appimagetool"

mkdir -p dist
# APPIMAGE_EXTRACT_AND_RUN: appimagetool runs without FUSE (CI containers).
APPIMAGE_EXTRACT_AND_RUN=1 ARCH="$ARCH" "$TOOLS/appimagetool" --no-appstream --runtime-file "$TOOLS/runtime" \
  "$APPDIR" "dist/GalaxyConnect-$ARCH.AppImage"
echo "Built dist/GalaxyConnect-$ARCH.AppImage"
