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

# Everything is inside a function that is only called on the last line, so a download of this
# script that was cut short does nothing at all instead of running half of it.
main() {
    repo="SuperFastMart/ErgoRDP"
    # What a genuine build is signed with (see RELEASING.md).
    requirement='identifier "io.github.superfastmart.ergordp" and certificate leaf = H"0c91e76e857dbc26a351a0894316b004de1a3fc3"'
    # Older genuine builds are refused, so nobody can be handed one with a known weakness.
    oldest_allowed="0.1.2"
    destination="${ERGORDP_INSTALL_DIR:-/Applications}"

    [ "$(uname -s)" = "Darwin" ] || { echo "ErgoRDP is a Mac app." >&2; exit 1; }
    [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || { echo "ErgoRDP needs macOS 14 (Sonoma) or later." >&2; exit 1; }
    if pgrep -xq ErgoRDP; then
        echo "ErgoRDP is running. Quit it first (this closes its sessions), then run this again." >&2
        exit 1
    fi

    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT

    echo "Finding the newest version..."
    feed="$(fetch "https://github.com/$repo/releases/latest/download/appcast.xml")"
    url="$(printf '%s' "$feed" | sed -n 's/.*enclosure url="\([^"]*\)".*/\1/p' | head -n 1)"
    case "$url" in
        "https://github.com/$repo/releases/download/"*) ;;
        *) echo "Could not find a release to download." >&2; exit 1 ;;
    esac

    echo "Downloading..."
    fetch "$url" > "$work/ErgoRDP.zip"
    ditto -x -k "$work/ErgoRDP.zip" "$work/unpacked"
    app="$work/unpacked/ErgoRDP.app"

    echo "Checking its signature..."
    if ! codesign --verify --deep --strict -R="$requirement" "$app" 2>/dev/null; then
        echo "The download is not signed by the ErgoRDP project. Nothing was installed." >&2
        exit 1
    fi
    # Read the version from the app itself, now that its contents are known to be genuine.
    version="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist")"
    if [ "$(printf '%s\n%s\n' "$oldest_allowed" "$version" | sort -t. -k1,1n -k2,2n -k3,3n | head -n 1)" != "$oldest_allowed" ]; then
        echo "The download is ErgoRDP $version, which is older than this installer allows ($oldest_allowed). Nothing was installed." >&2
        exit 1
    fi

    rm -rf "$destination/ErgoRDP.app"
    ditto "$app" "$destination/ErgoRDP.app"
    echo "Installed ErgoRDP $version in $destination. Open it from there, or run:  open -a ErgoRDP"
}

# HTTPS only, including anywhere the download is redirected to.
fetch() {
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL "$1"
}

main "$@"
