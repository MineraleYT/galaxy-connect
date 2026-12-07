#!/bin/bash
# Regenerates Resources/AppIcon.icns and Resources/AppIcon.png from the menu bar mark.
set -euo pipefail
cd "$(dirname "$0")/.."
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cp Sources/GalaxyConnect/DesignSystem/MenuBarIcon.swift "$TMP/MenuBarIcon.swift"
cp scripts/make-icon.swift "$TMP/main.swift"
swiftc -O -o "$TMP/make-icon" "$TMP/MenuBarIcon.swift" "$TMP/main.swift"
"$TMP/make-icon"
