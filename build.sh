#!/bin/sh
# Builds the helper and puts the installable folder in dist/.
#   ./build.sh           for this system
#   ./build.sh windows   for 64-bit Windows, with the mingw-w64 cross compiler
set -e
cd "$(dirname "$0")"
if [ "$1" = windows ]; then
    cargo build --release --target x86_64-pc-windows-gnu
    out=dist/windows/mpv-oped
    mkdir -p "$out"
    cp target/x86_64-pc-windows-gnu/release/oped.exe "$out/"
else
    cargo build --release
    out=dist/mpv-oped
    mkdir -p "$out"
    cp target/release/oped "$out/"
fi
cp main.lua "$out/"
echo "Ready: $out"
