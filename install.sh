#!/bin/sh
# Installs the newest ErgoRDP into /Applications.
#
#   curl -fsSL https://raw.githubusercontent.com/SuperFastMart/ErgoRDP/main/install.sh | sh
#
# Why this exists: ErgoRDP is not signed with a paid Apple developer certificate, so a copy
# downloaded with a web browser is stopped by macOS on first launch ("Apple could not verify...")
# until it is allowed in System Settings. A copy fetched by this script is not marked as a
# browser download, so it opens normally. In place of Apple's check, the script confirms the
# app carries the ErgoRDP project's own signature before installing it.
set -eu

repo="SuperFastMart/ErgoRDP"
# What a genuine build is signed with (see RELEASING.md).
requirement='identifier "io.github.superfastmart.ergordp" and certificate leaf = H"0c91e76e857dbc26a351a0894316b004de1a3fc3"'
destination="${ERGORDP_INSTALL_DIR:-/Applications}"

[ "$(uname -s)" = "Darwin" ] || { echo "ErgoRDP is a Mac app." >&2; exit 1; }
[ "$(uname -m)" = "arm64" ] || { echo "ErgoRDP needs an Apple Silicon Mac; Intel Macs are not supported." >&2; exit 1; }
if pgrep -xq ErgoRDP; then
    echo "ErgoRDP is running. Quit it first (this closes its sessions), then run this again." >&2
    exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "Finding the newest version..."
feed="$(curl -fsSL "https://github.com/$repo/releases/latest/download/appcast.xml")"
url="$(printf '%s' "$feed" | sed -n 's/.*enclosure url="\([^"]*\)".*/\1/p' | head -n 1)"
version="$(printf '%s' "$feed" | sed -n 's/.*<sparkle:shortVersionString>\([^<]*\)<.*/\1/p' | head -n 1)"
[ -n "$url" ] || { echo "Could not find a release to download." >&2; exit 1; }

echo "Downloading ErgoRDP $version..."
curl -fsSL -o "$work/ErgoRDP.zip" "$url"
ditto -x -k "$work/ErgoRDP.zip" "$work/unpacked"

echo "Checking its signature..."
if ! codesign --verify --deep --strict -R="$requirement" "$work/unpacked/ErgoRDP.app" 2>/dev/null; then
    echo "The download is not signed by the ErgoRDP project. Nothing was installed." >&2
    exit 1
fi

rm -rf "$destination/ErgoRDP.app"
ditto "$work/unpacked/ErgoRDP.app" "$destination/ErgoRDP.app"
echo "Installed ErgoRDP $version in $destination. Open it from there, or run:  open -a ErgoRDP"
