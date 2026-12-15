#!/bin/zsh
# Builds the app into ./build. Needs only the Xcode command-line tools, plus either cmake
# (to build the bundled FreeRDP, the default) or Homebrew's FreeRDP.
#
#   ./scripts/build-app.sh                     development build, version "0.0.0"
#   ./scripts/build-app.sh 1.2.0               build that version (release.sh does this)
#   ./scripts/build-app.sh 1.2.0 --app-store   the Mac App Store build of it, into
#                                              ./build/app-store (app-store.sh does this)
#
# The Mac App Store build is sandboxed and has no updater. Built here it is signed like any
# other build, so it runs on this Mac for testing; app-store.sh signs it for Apple.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/config.sh

version="0.0.0"
store=""
for argument in "$@"; do
    case "$argument" in
        --app-store) store=1 ;;
        -*) echo "usage: build-app.sh [version] [--app-store]" >&2; exit 64 ;;
        *) version="$argument" ;;
    esac
done

if [[ -n "$store" ]]; then
    app="$build_dir/app-store/$app_name.app"
    # Package.swift reads this and leaves the updater out.
    export ERGORDP_APP_STORE=1
else
    app="$build_dir/$app_name.app"
    unset ERGORDP_APP_STORE
fi

# Bundle FreeRDP into the app unless Homebrew's is being used instead. build-deps.sh returns
# at once when what it builds is already there and current.
if [[ -n "${ERGORDP_USE_HOMEBREW_FREERDP:-}" && ! -e vendor/prefix && -d /opt/homebrew/opt/freerdp ]]; then
    echo "Using Homebrew's FreeRDP: this build only runs on this kind of Mac, and where it is installed."
    archs=("$(uname -m)")
else
    ./scripts/build-deps.sh
    # A universal app: one for Apple Silicon, one for Intel, joined below.
    archs=(arm64 x86_64)
fi

binaries=()
for arch in $archs; do
    swift build -c release --arch "$arch" --product ErgoRDP
    binaries+=(".build/$arch-apple-macosx/release/ErgoRDP")
done

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
lipo -create "${binaries[@]}" -output "$app/Contents/MacOS/$app_name"
# Drop the debugging entries, which name every source file by its full path on this machine.
strip -S "$app/Contents/MacOS/$app_name" 2>/dev/null
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp LICENSE "$app/Contents/Resources/"
# The licences of what is built in travel with the app.
if [[ -f vendor/prefix/lib/libfreerdp3.a ]]; then
    cp vendor/src/FreeRDP-*/LICENSE "$app/Contents/Resources/FreeRDP-LICENSE.txt"
    cp vendor/src/openssl-*/LICENSE.txt "$app/Contents/Resources/OpenSSL-LICENSE.txt"
fi

variant_keys=""
if [[ -n "$store" ]]; then
    # No updater, so its section is left out of the notices too.
    awk '/^## Sparkle$/ { skipping = 1; next } /^## / { skipping = 0 } !skipping' \
        THIRD-PARTY-NOTICES.md > "$app/Contents/Resources/THIRD-PARTY-NOTICES.md"
    # What the app does with the kinds of data Apple asks about (it collects none).
    cp Resources/PrivacyInfo.xcprivacy "$app/Contents/Resources/"
else
    cp THIRD-PARTY-NOTICES.md "$app/Contents/Resources/"
    cp .build/artifacts/sparkle/Sparkle/LICENSE "$app/Contents/Resources/Sparkle-LICENSE.txt"

    # The updater, which comes built for both kinds of Mac.
    sparkle=".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
    mkdir -p "$app/Contents/Frameworks"
    ditto "$sparkle" "$app/Contents/Frameworks/Sparkle.framework"

    # Only a numbered version updates itself. A development build (0.0.0) would otherwise be
    # offered every release as an "update", replacing newer code with older.
    if [[ "$version" != "0.0.0" ]]; then
        variant_keys="    <key>SUFeedURL</key><string>${update_feed}</string>
    <key>SUPublicEDKey</key><string>${update_public_key}</string>
    <key>SUEnableAutomaticChecks</key><true/>
    <key>SUVerifyUpdateBeforeExtraction</key><true/>
    <key>SURequireSignedFeed</key><true/>"
    fi
fi

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${app_name}</string>
    <key>CFBundleDisplayName</key><string>${app_name}</string>
    <key>CFBundleIdentifier</key><string>${bundle_id}</string>
    <key>CFBundleExecutable</key><string>${app_name}</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${version}</string>
    <key>CFBundleVersion</key><string>${version}</string>
    <key>LSMinimumSystemVersion</key><string>${macos_minimum}</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHumanReadableCopyright</key><string>Released under the MIT licence.</string>
    <key>NSLocalNetworkUsageDescription</key><string>${app_name} connects to the Windows PCs you add to it.</string>
${variant_keys}
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>RDCMan Connection File</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Default</string>
            <key>LSItemContentTypes</key>
            <array><string>com.microsoft.rdcman.rdg</string></array>
        </dict>
    </array>
    <key>UTExportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key><string>io.github.superfastmart.ergordp.node</string>
            <key>UTTypeDescription</key><string>ErgoRDP group or server</string>
            <key>UTTypeConformsTo</key>
            <array><string>public.data</string></array>
        </dict>
    </array>
    <key>UTImportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key><string>com.microsoft.rdcman.rdg</string>
            <key>UTTypeDescription</key><string>RDCMan Connection File</string>
            <key>UTTypeConformsTo</key>
            <array><string>public.xml</string></array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array><string>rdg</string></array>
            </dict>
        </dict>
    </array>
</dict>
</plist>
PLIST

# Sign with the local identity from scripts/setup-signing.sh when there is one, so every build is
# the same app to the macOS Keychain and saved passwords keep working without a prompt.
# Everything inside the updater framework is signed first, then the app around it.
#
# "--options runtime" is the hardened runtime: macOS then refuses to load other code into the
# app (DYLD_INSERT_LIBRARIES and the like) or let another process attach to it. Saved passwords
# are released to anything running under ErgoRDP's signature, so nothing else may get inside.
if [[ -f "$signing_keychain" && -f "$signing_dir/keychain-password" ]]; then
    security unlock-keychain -p "$(<"$signing_dir/keychain-password")" "$signing_keychain"
    sign() { codesign --force --options runtime --keychain "$signing_keychain" --sign "$signing_identity" "$@"; }
else
    echo "warning: no local signing identity (run scripts/setup-signing.sh); signing ad-hoc," >&2
    echo "         so the Keychain will ask again for saved passwords after this build." >&2
    sign() { codesign --force --options runtime --sign - "$@"; }
fi
# A synced folder (OneDrive, iCloud Drive) marks the files in it with attributes of its own, and
# copies carry them along. codesign refuses to sign over some of them, so they come off first.
xattr -cr "$app"
if [[ -n "$store" ]]; then
    sign --entitlements Resources/ErgoRDP-AppStore.entitlements "$app"
else
    framework="$app/Contents/Frameworks/Sparkle.framework"
    sign "$framework/Versions/B/XPCServices/Installer.xpc"
    sign --preserve-metadata=entitlements "$framework/Versions/B/XPCServices/Downloader.xpc"
    sign "$framework/Versions/B/Autoupdate"
    sign "$framework/Versions/B/Updater.app"
    sign "$framework"
    sign --entitlements Resources/ErgoRDP.entitlements "$app"
fi
codesign --verify --deep --strict "$app"

# The store allows no updater of the app's own, so no trace of one may be left in that build.
if [[ -n "$store" ]] && traces="$(grep -rli --binary-files=text -e "sparkle" -e "SUFeedURL" "$app")"; then
    echo "error: these files in the Mac App Store build still mention the updater:" >&2
    echo "$traces" >&2
    exit 1
fi

# Nothing in the app may name the machine that built it.
if leaks="$(grep -rl --binary-files=text -e "/Users/" -e "$HOME" "$app")"; then
    echo "error: these files in the app contain a path from this machine:" >&2
    echo "$leaks" >&2
    exit 1
fi
echo "Built $app (version $version${store:+, for the Mac App Store})"
