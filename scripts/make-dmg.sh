#!/bin/bash
# Packs dist/Galaxy Connect.app into dist/GalaxyConnect.dmg: a window with the app,
# a link to Applications and a background showing where to drag it
# (Resources/DMGBackground.tiff, from scripts/make-dmg-background.swift).
# The window layout is written with dmgbuild, which needs no Finder (works on CI).
set -euo pipefail
cd "$(dirname "$0")/.."
APP="dist/Galaxy Connect.app"
OUT="dist/GalaxyConnect.dmg"
DMGBUILD_VERSION="2.0.0"
[ -d "$APP" ] || { echo "Missing $APP: run scripts/build-app.sh first" >&2; exit 1; }

VENV="$(mktemp -d)/venv"
trap 'rm -rf "$(dirname "$VENV")"' EXIT
python3 -m venv "$VENV"
"$VENV/bin/pip" install --quiet --disable-pip-version-check "dmgbuild==$DMGBUILD_VERSION"

rm -f "$OUT"
"$VENV/bin/dmgbuild" -s scripts/dmg-settings.py \
  -D app="$APP" -D resources="$PWD/Resources" \
  "Galaxy Connect" "$OUT"
hdiutil verify "$OUT"
echo "Built $OUT"
