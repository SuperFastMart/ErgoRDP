#!/bin/zsh
# Builds the Mac App Store version and packages it for upload to App Store Connect.
#
#   ./scripts/app-store.sh 1.2.0
#
# What it makes in ./build/app-store:
#   ErgoRDP.app          the sandboxed app, signed with the Apple Distribution certificate
#   ErgoRDP-1.2.0.pkg    the installer package to upload
#
# Nothing is uploaded. Needs a paid Apple Developer Program membership and, from it, the two
# certificates and the provisioning profile described in RELEASING.md.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/config.sh

version="${1:-}"
if [[ ! "$version" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]]; then
    echo "usage: app-store.sh <version like 1.2.0>" >&2
    exit 64
fi

[[ -f "$app_store_profile" ]] || { echo "No provisioning profile at $app_store_profile (see RELEASING.md)." >&2; exit 1; }
security find-identity -v -p codesigning | grep -q "$app_store_app_identity" \
    || { echo "No \"$app_store_app_identity\" certificate in the keychain (see RELEASING.md)." >&2; exit 1; }
security find-identity -v | grep -q "$app_store_installer_identity" \
    || { echo "No \"$app_store_installer_identity\" certificate in the keychain (see RELEASING.md)." >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The profile says which team and which app it is for. It must be for this app: Apple refuses
# a signature whose profile names another.
security cms -D -i "$app_store_profile" -o "$work/profile.plist"
team="$(/usr/libexec/PlistBuddy -c "Print :TeamIdentifier:0" "$work/profile.plist")"
application="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" "$work/profile.plist")"
if [[ "$application" != "$team.$bundle_id" ]]; then
    echo "The provisioning profile is for $application, not $team.$bundle_id." >&2
    exit 1
fi

./scripts/test.sh
./scripts/build-app.sh "$version" --app-store

app="$build_dir/app-store/$app_name.app"
pkg="$build_dir/app-store/$app_name-$version.pkg"

# The store copy carries its own FreeRDP: nothing from Homebrew may be needed at run time.
if otool -L "$app/Contents/MacOS/$app_name" | grep -q "/opt/homebrew\|/usr/local"; then
    echo "The app still depends on libraries outside the bundle:" >&2
    otool -L "$app/Contents/MacOS/$app_name" | grep "/opt/homebrew\|/usr/local" >&2
    exit 1
fi
for arch in arm64 x86_64; do
    lipo "$app/Contents/MacOS/$app_name" -verify_arch "$arch" \
        || { echo "The app was not built for $arch." >&2; exit 1; }
done

# Sign again, this time as Apple expects: with the profile inside the app, and with the two
# entitlements that tie the signature to the team and the app.
cp Resources/ErgoRDP-AppStore.entitlements "$work/entitlements.plist"
/usr/libexec/PlistBuddy \
    -c "Add :com.apple.application-identifier string $application" \
    -c "Add :com.apple.developer.team-identifier string $team" "$work/entitlements.plist"
cp "$app_store_profile" "$app/Contents/embedded.provisionprofile"
# Apple refuses an upload in which any file is still marked as downloaded from the internet,
# as the profile usually is.
xattr -cr "$app"
codesign --force --options runtime --timestamp --entitlements "$work/entitlements.plist" \
    --sign "$app_store_app_identity" "$app"
codesign --verify --deep --strict "$app"

rm -f "$pkg"
productbuild --component "$app" /Applications --sign "$app_store_installer_identity" "$pkg"

echo
echo "Mac App Store build $version:"
echo "  $pkg"
echo "Nothing was uploaded. Upload the package with Transporter or Xcode (see RELEASING.md)."
