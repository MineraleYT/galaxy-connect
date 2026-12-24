#!/bin/bash
# Builds dist/Galaxy Connect.app (macOS only). Ad-hoc signed; not notarized.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${CONFIG:-release}"
fail() { echo "build-app.sh: $*" >&2; exit 1; }
# The newest release tag in the current commit, plus that commit. Releases are tagged on main's merge
# commits, which dev does not contain: the branch merged there (the second parent) counts too.
source_version() {
  local tag commit
  commit="$(git rev-parse --short HEAD 2>/dev/null)" || return 1
  for tag in $(git -c versionsort.suffix=- tag --list 'v[0-9]*' --sort=-version:refname); do
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || continue
    if git merge-base --is-ancestor "$tag" HEAD 2>/dev/null || git merge-base --is-ancestor "$tag^2" HEAD 2>/dev/null; then
      echo "${tag#v}+g$commit"
      return 0
    fi
  done
  return 1
}
# Signing. With an Apple Development (or Developer ID) certificate the
# Keychain trusts every rebuild; ad-hoc signatures are tied to each build's
# hash, so macOS asks for the login password after every update.
# SIGN_IDENTITY=- forces ad-hoc: CI uses it so published builds never carry a
# personal certificate (it embeds the developer's name and email).
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application|Apple Development/ { print $2; exit }')}"
if [ "$IDENTITY" = "-" ]; then IDENTITY=""; fi
# Camera share webcam: a CoreMediaIO system extension. macOS installs it only
# from an app signed by a team allowed to install system extensions, so it is
# bundled only with TEAM_ID set, a signing certificate of that team and
# APP_PROFILE, a provisioning profile of that team with the System Extension
# capability (EXT_PROFILE, the extension's own profile, is optional). Without
# the app profile macOS refuses to launch an app that claims the
# system-extension entitlement, so check it here, before the long build.
# No SIP changes.
if [ -n "${TEAM_ID:-}" ]; then
  [[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || fail "TEAM_ID must be a 10-character team ID (got '$TEAM_ID')"
  [ -n "$IDENTITY" ] || fail "TEAM_ID needs a signing certificate of that team (none found, or SIGN_IDENTITY=-)"
  [ -n "${APP_PROFILE:-}" ] || fail "TEAM_ID needs APP_PROFILE, a provisioning profile with the System Extension capability"
  [ -f "$APP_PROFILE" ] || fail "APP_PROFILE not found: $APP_PROFILE"
  if [ -n "${EXT_PROFILE:-}" ] && [ ! -f "$EXT_PROFILE" ]; then fail "EXT_PROFILE not found: $EXT_PROFILE"; fi
  PROFILE_PLIST="$(mktemp)"
  trap 'rm -f "$PROFILE_PLIST"' EXIT
  security cms -D -i "$APP_PROFILE" > "$PROFILE_PLIST" 2>/dev/null || fail "APP_PROFILE is not a provisioning profile: $APP_PROFILE"
  profile_value() { /usr/libexec/PlistBuddy -c "Print :$1" "$PROFILE_PLIST" 2>/dev/null || true; }
  [ "$(profile_value TeamIdentifier:0)" = "$TEAM_ID" ] || fail "APP_PROFILE belongs to team '$(profile_value TeamIdentifier:0)', not $TEAM_ID"
  [ "$(profile_value Entitlements:com.apple.developer.system-extension.install)" = "true" ] \
    || fail "APP_PROFILE lacks the System Extension capability (com.apple.developer.system-extension.install)"
  rm -f "$PROFILE_PLIST"
fi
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
# without it only report updates, and take their version from git: the newest release they contain
# plus the commit (0.1.7-beta.30+g7fcc33bd). Without git or tags they keep Info.plist's version.
if [ -n "${APP_VERSION:-}" ]; then
  PLIST="$APP/Contents/Info.plist"
  plutil -replace CFBundleShortVersionString -string "${APP_VERSION%%-*}" "$PLIST"
  plutil -replace CFBundleVersion -string "${BUILD_NUMBER:-1}" "$PLIST"
  plutil -replace GalaxyConnectVersion -string "$APP_VERSION" "$PLIST"
  plutil -replace GalaxyConnectInstallsUpdates -bool YES "$PLIST"
elif SOURCE_VERSION="$(source_version)"; then
  PLIST="$APP/Contents/Info.plist"
  plutil -replace CFBundleShortVersionString -string "${SOURCE_VERSION%%[-+]*}" "$PLIST"
  plutil -replace CFBundleVersion -string "$(git rev-list --count HEAD)" "$PLIST"
  plutil -replace GalaxyConnectVersion -string "$SOURCE_VERSION" "$PLIST"
  echo "Version $SOURCE_VERSION (from git)"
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
APP_ENTITLEMENTS=()
APP_SIGN_FLAGS=()
if [ -n "${TEAM_ID:-}" ]; then
  swift build -c "$CONFIG" "${ARCH_FLAGS[@]}" --product GalaxyCamera
  EXT="$APP/Contents/Library/SystemExtensions/io.github.mineraleyt.galaxyconnect.camera.systemextension"
  mkdir -p "$EXT/Contents/MacOS"
  cp "$BIN_DIR/GalaxyCamera" "$EXT/Contents/MacOS/GalaxyCamera"
  sed "s/__TEAM_ID__/$TEAM_ID/g" Resources/CameraExtension/Info.plist > "$EXT/Contents/Info.plist"
  # The extension carries the app's version: macOS replaces an installed system
  # extension only with one of a different version. Builds without APP_VERSION
  # change version with every commit; to replace an installed extension without
  # a new commit, set APP_VERSION and BUILD_NUMBER.
  for key in CFBundleShortVersionString CFBundleVersion; do
    plutil -replace "$key" -string "$(plutil -extract "$key" raw "$APP/Contents/Info.plist")" "$EXT/Contents/Info.plist"
  done
  if [ -n "${EXT_PROFILE:-}" ]; then cp "$EXT_PROFILE" "$EXT/Contents/embedded.provisionprofile"; fi
  cp "$APP_PROFILE" "$APP/Contents/embedded.provisionprofile"
  ENT_DIR="$(mktemp -d)"
  sed "s/__TEAM_ID__/$TEAM_ID/g" Resources/CameraExtension/GalaxyCamera.entitlements > "$ENT_DIR/camera.entitlements"
  sed "s/__TEAM_ID__/$TEAM_ID/g" Resources/CameraExtension/GalaxyConnect.entitlements > "$ENT_DIR/app.entitlements"
  codesign --force --options runtime --sign "$IDENTITY" --entitlements "$ENT_DIR/camera.entitlements" "$EXT"
  APP_ENTITLEMENTS=(--entitlements "$ENT_DIR/app.entitlements")
  # Hardened runtime, needed for notarization; app.entitlements lists what it would otherwise block.
  APP_SIGN_FLAGS=(--options runtime)
  echo "Bundled the camera extension for team $TEAM_ID"
fi
if [ -n "$IDENTITY" ]; then
  echo "Signing with: $IDENTITY"
  codesign --force ${APP_SIGN_FLAGS[@]+"${APP_SIGN_FLAGS[@]}"} --sign "$IDENTITY" ${APP_ENTITLEMENTS[@]+"${APP_ENTITLEMENTS[@]}"} "$APP"
else
  echo "No signing certificate found; signing ad-hoc (Keychain will ask again after each rebuild)."
  codesign --force --sign - --requirements '=designated => identifier "io.github.mineraleyt.galaxyconnect"' "$APP"
fi
codesign --verify --strict "$APP"
echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/GalaxyConnect"))"
