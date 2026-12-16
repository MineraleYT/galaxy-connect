#!/bin/sh
# Builds and installs gtk4-layer-shell (the tray panel's placement on Wayland) from its source,
# for distributions that don't package it yet, such as Ubuntu 24.04. Needs meson, ninja,
# libgtk-4-dev, libwayland-dev and wayland-protocols.
# Usage: scripts/install-gtk4-layer-shell.sh [prefix]   (default /usr/local)
set -eu

VERSION=1.3.0
SHA256=1ebb01ab14e98afd1727f68f64981c37bd23305b1f131f5667c02b94cf593192
PREFIX=${1:-/usr/local}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fsSL -o "$work/source.tar.gz" "https://github.com/wmww/gtk4-layer-shell/archive/refs/tags/v$VERSION.tar.gz"
echo "$SHA256  $work/source.tar.gz" | sha256sum -c -
tar -xzf "$work/source.tar.gz" -C "$work"
# libdir=lib: Ubuntu's loader does not search lib64, where meson would put it.
meson setup "$work/build" "$work/gtk4-layer-shell-$VERSION" --prefix="$PREFIX" --libdir=lib --buildtype=release \
    -Dintrospection=false -Dvapi=false -Dexamples=false -Ddocs=false -Dtests=false -Dsmoke-tests=false
ninja -C "$work/build" install
ldconfig 2>/dev/null || true
