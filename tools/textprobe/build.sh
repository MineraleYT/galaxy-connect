#!/bin/bash
# Builds textprobe and signs it like the app (ad-hoc, designated requirement = the app's identifier),
# so the Keychain lets it read the app's Samsung sign-in without asking for the password.
set -euo pipefail
cd "$(dirname "$0")"
swift build
codesign --force --sign - --identifier io.github.mineraleyt.galaxyconnect \
  --requirements '=designated => identifier "io.github.mineraleyt.galaxyconnect"' .build/debug/textprobe
echo ".build/debug/textprobe"
