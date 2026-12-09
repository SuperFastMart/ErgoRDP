#!/bin/zsh
# Builds the app into ./build. Needs only the Xcode command-line tools, plus either cmake
# (to build the bundled FreeRDP, the default) or Homebrew's FreeRDP.
#
#   ./scripts/build-app.sh            development build, version "0.0.0"
#   ./scripts/build-app.sh 1.2.0      build that version (release.sh does this)
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/config.sh

version="${1:-0.0.0}"
app="build/$app_name.app"

# Bundle FreeRDP into the app unless Homebrew's is being used instead.
if [[ ! -f vendor/prefix/lib/libfreerdp3.a ]]; then
    if [[ -n "${ERGORDP_USE_HOMEBREW_FREERDP:-}" && -d /opt/homebrew/opt/freerdp ]]; then
        echo "Using Homebrew's FreeRDP: this build only runs where it is installed."
    else
        ./scripts/build-deps.sh
    fi
fi

swift build -c release --product ErgoRDP

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
cp ".build/release/ErgoRDP" "$app/Contents/MacOS/$app_name"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp LICENSE THIRD-PARTY-NOTICES.md "$app/Contents/Resources/"
# The licences of what is built in travel with the app.
cp .build/artifacts/sparkle/Sparkle/LICENSE "$app/Contents/Resources/Sparkle-LICENSE.txt"
if [[ -f vendor/prefix/lib/libfreerdp3.a ]]; then
    cp vendor/src/FreeRDP-*/LICENSE "$app/Contents/Resources/FreeRDP-LICENSE.txt"
    cp vendor/src/openssl-*/LICENSE.txt "$app/Contents/Resources/OpenSSL-LICENSE.txt"
fi

# The updater. Copied for Apple Silicon only, which drops the Intel half.
sparkle=".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
ditto --arch arm64 "$sparkle" "$app/Contents/Frameworks/Sparkle.framework"

# Only a numbered version updates itself. A development build (0.0.0) would otherwise be
# offered every release as an "update", replacing newer code with older.
updater_keys=""
if [[ "$version" != "0.0.0" ]]; then
    updater_keys="    <key>SUFeedURL</key><string>${update_feed}</string>
    <key>SUPublicEDKey</key><string>${update_public_key}</string>
    <key>SUEnableAutomaticChecks</key><true/>"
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
${updater_keys}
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
if [[ -f "$signing_keychain" && -f "$signing_dir/keychain-password" ]]; then
    security unlock-keychain -p "$(<"$signing_dir/keychain-password")" "$signing_keychain"
    sign() { codesign --force --keychain "$signing_keychain" --sign "$signing_identity" "$@"; }
else
    echo "warning: no local signing identity (run scripts/setup-signing.sh); signing ad-hoc," >&2
    echo "         so the Keychain will ask again for saved passwords after this build." >&2
    sign() { codesign --force --sign - "$@"; }
fi
framework="$app/Contents/Frameworks/Sparkle.framework"
sign "$framework/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$framework/Versions/B/XPCServices/Downloader.xpc"
sign "$framework/Versions/B/Autoupdate"
sign "$framework/Versions/B/Updater.app"
sign "$framework"
sign "$app"
codesign --verify --deep --strict "$app"
echo "Built $app (version $version)"
