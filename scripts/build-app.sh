#!/bin/bash
# Builds dist/Galaxy Connect.app (macOS only). Ad-hoc signed; not notarized.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${CONFIG:-release}"
# Call audio libraries (pinned, checksum-verified). Skip with GALAXY_SKIP_CALLING=1: the app then builds without calls.
if [ "${GALAXY_SKIP_CALLING:-0}" != "1" ]; then
    python3 -I scripts/build-calling-libs.py
fi
# Universal app (Apple Silicon and Intel). ARCHS=arm64 (or x86_64) builds one architecture only,
# quicker for local testing.
ARCHS="${ARCHS:-arm64 x86_64}"
ARCH_FLAGS=()
for arch in $ARCHS; do ARCH_FLAGS+=(--arch "$arch"); done
swift build -c "$CONFIG" "${ARCH_FLAGS[@]}" --product GalaxyConnect
BIN_DIR="$(swift build -c "$CONFIG" "${ARCH_FLAGS[@]}" --show-bin-path)"
BIN="$BIN_DIR/GalaxyConnect"
for arch in $ARCHS; do
  lipo "$BIN" -verify_arch "$arch" || { echo "GalaxyConnect lacks $arch (got: $(lipo -archs "$BIN"))" >&2; exit 1; }
done
APP="dist/Galaxy Connect.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/GalaxyConnect"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Release builds (.github/workflows/release.yml) set APP_VERSION (e.g. 0.2.0-beta) and
# BUILD_NUMBER: the app shows that version and installs updates from GitHub by itself. Builds
# without it keep Info.plist's version and only report updates.
if [ -n "${APP_VERSION:-}" ]; then
  PLIST="$APP/Contents/Info.plist"
  plutil -replace CFBundleShortVersionString -string "${APP_VERSION%%-*}" "$PLIST"
  plutil -replace CFBundleVersion -string "${BUILD_NUMBER:-1}" "$PLIST"
  plutil -replace GalaxyConnectVersion -string "$APP_VERSION" "$PLIST"
  plutil -replace GalaxyConnectInstallsUpdates -bool YES "$PLIST"
fi
cp LICENSE NOTICE.md Resources/AppIcon.icns "$APP/Contents/Resources/"
# Translations: SwiftPM compiles the String Catalogs into the target's resource bundle. The
# .lproj folders go straight into the app so Bundle.main (SwiftUI's default) finds them.
STRINGS="$(dirname "$BIN")/GalaxyConnect_GalaxyConnect.bundle"
if [ -d "$STRINGS/Contents/Resources" ]; then STRINGS="$STRINGS/Contents/Resources"; fi
cp -R "$STRINGS/"*.lproj "$APP/Contents/Resources/"
# Italian is the source language, so its keys are the text and the catalog has no Italian table.
# An empty one stops macOS from falling back to the English table (the development region).
[ -f "$APP/Contents/Resources/it.lproj/Localizable.strings" ] || : > "$APP/Contents/Resources/it.lproj/Localizable.strings"
# Development helper for Second screen: UDP relay pushed to the tablet with adb.
if command -v go >/dev/null 2>&1; then
  (cd tools/udprelay && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags "-s -w" -o udprelay-arm64 .)
fi
if [ -f tools/udprelay/udprelay-arm64 ]; then cp tools/udprelay/udprelay-arm64 "$APP/Contents/Resources/"; fi
# Signing. With an Apple Development (or Developer ID) certificate the
# Keychain trusts every rebuild; ad-hoc signatures are tied to each build's
# hash, so macOS asks for the login password after every update.
# SIGN_IDENTITY=- forces ad-hoc: CI uses it so published builds never carry a
# personal certificate (it embeds the developer's name and email).
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application|Apple Development/ { print $2; exit }')}"
if [ "$IDENTITY" = "-" ]; then IDENTITY=""; fi
# Camera share webcam: a CoreMediaIO system extension. macOS installs it only
# from an app signed by a team allowed to install system extensions, so it is
# bundled only with TEAM_ID set (and APP_PROFILE, a provisioning profile with
# the System Extension capability; EXT_PROFILE optional). No SIP changes.
APP_ENTITLEMENTS=()
if [ -n "${TEAM_ID:-}" ] && [ -n "$IDENTITY" ]; then
  swift build -c "$CONFIG" "${ARCH_FLAGS[@]}" --product GalaxyCamera
  EXT="$APP/Contents/Library/SystemExtensions/io.github.mineraleyt.galaxyconnect.camera.systemextension"
  mkdir -p "$EXT/Contents/MacOS"
  cp "$BIN_DIR/GalaxyCamera" "$EXT/Contents/MacOS/GalaxyCamera"
  sed "s/__TEAM_ID__/$TEAM_ID/g" Resources/CameraExtension/Info.plist > "$EXT/Contents/Info.plist"
  if [ -n "${EXT_PROFILE:-}" ]; then cp "$EXT_PROFILE" "$EXT/Contents/embedded.provisionprofile"; fi
  if [ -n "${APP_PROFILE:-}" ]; then cp "$APP_PROFILE" "$APP/Contents/embedded.provisionprofile"; fi
  ENT_DIR="$(mktemp -d)"
  sed "s/__TEAM_ID__/$TEAM_ID/g" Resources/CameraExtension/GalaxyCamera.entitlements > "$ENT_DIR/camera.entitlements"
  sed "s/__TEAM_ID__/$TEAM_ID/g" Resources/CameraExtension/GalaxyConnect.entitlements > "$ENT_DIR/app.entitlements"
  codesign --force --options runtime --sign "$IDENTITY" --entitlements "$ENT_DIR/camera.entitlements" "$EXT"
  APP_ENTITLEMENTS=(--entitlements "$ENT_DIR/app.entitlements")
  echo "Bundled the camera extension for team $TEAM_ID"
fi
if [ -n "$IDENTITY" ]; then
  echo "Signing with: $IDENTITY"
  codesign --force --sign "$IDENTITY" ${APP_ENTITLEMENTS[@]+"${APP_ENTITLEMENTS[@]}"} "$APP"
else
  echo "No signing certificate found; signing ad-hoc (Keychain will ask again after each rebuild)."
  codesign --force --sign - --requirements '=designated => identifier "io.github.mineraleyt.galaxyconnect"' "$APP"
fi
codesign --verify --strict "$APP"
echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/GalaxyConnect"))"
