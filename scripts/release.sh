#!/bin/zsh
# Builds a release and, with --publish, puts it on GitHub.
#
#   ./scripts/release.sh 1.2.0             build everything into ./dist and stop
#   ./scripts/release.sh 1.2.0 --publish   also tag v1.2.0 and create the GitHub release
#
# What it makes in ./dist:
#   ErgoRDP-1.2.0.dmg   what people download the first time
#   ErgoRDP-1.2.0.zip   what the app downloads to update itself
#   appcast.xml        the update feed: names the newest version and carries the signature
#                      the app checks before installing anything
#
# Needs the signing identity and update key from scripts/setup-signing.sh (see RELEASING.md).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/config.sh

version="${1:-}"
publish="${2:-}"
if [[ ! "$version" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]]; then
    echo "usage: release.sh <version like 1.2.0> [--publish]" >&2
    exit 64
fi
tag="v$version"

[[ -f "$signing_keychain" ]] || { echo "No signing identity: run scripts/setup-signing.sh first." >&2; exit 1; }
[[ -f "$update_private_key" ]] || { echo "No update-signing key at $update_private_key (see RELEASING.md)." >&2; exit 1; }

if [[ "$publish" == "--publish" ]]; then
    [[ -z "$(git status --porcelain)" ]] || { echo "There are uncommitted changes; commit them first." >&2; exit 1; }
    git fetch --quiet origin
    [[ "$(git rev-parse HEAD)" == "$(git rev-parse '@{u}')" ]] || { echo "This branch is not pushed; push it first." >&2; exit 1; }
    if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then echo "Tag $tag already exists." >&2; exit 1; fi
fi

./scripts/test.sh
./scripts/build-app.sh "$version"

app="$build_dir/$app_name.app"
rm -rf dist
mkdir -p dist/feed
zip="dist/$app_name-$version.zip"
dmg="dist/$app_name-$version.dmg"

# A release that needs Homebrew would not run on anyone else's Mac.
if otool -L "$app/Contents/MacOS/$app_name" | grep -q "/opt/homebrew\|/usr/local"; then
    echo "The app still depends on libraries outside the bundle:" >&2
    otool -L "$app/Contents/MacOS/$app_name" | grep "/opt/homebrew\|/usr/local" >&2
    exit 1
fi

# A release runs on both Apple Silicon and Intel Macs.
for arch in arm64 x86_64; do
    lipo "$app/Contents/MacOS/$app_name" -verify_arch "$arch" \
        || { echo "The app was not built for $arch." >&2; exit 1; }
done

ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"

# The disk image: the app beside a shortcut to Applications, to drag one onto the other.
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
ditto "$app" "$staging/$app_name.app"
ln -s /Applications "$staging/Applications"
hdiutil create -quiet -volname "$app_name" -srcfolder "$staging" -fs HFS+ -format UDZO -ov "$dmg"

# The feed, signed with the update key. Sparkle refuses an update whose signature does not
# match the public key built into the copy that is running.
cp "$zip" dist/feed/
.build/artifacts/sparkle/Sparkle/bin/generate_appcast \
    --ed-key-file "$update_private_key" \
    --download-url-prefix "https://github.com/$github_repo/releases/download/$tag/" \
    --full-release-notes-url "https://github.com/$github_repo/releases" \
    --link "https://github.com/$github_repo" \
    -o dist/appcast.xml dist/feed
rm -rf dist/feed

echo
echo "Release $version is in ./dist:"
ls -lh dist | awk 'NR>1 {print "  " $9 "  " $5}'

if [[ "$publish" != "--publish" ]]; then
    echo
    echo "Nothing was published. To publish: ./scripts/release.sh $version --publish"
    exit 0
fi

git tag -a "$tag" -m "$app_name $version"
git push origin "$tag"
# Release notes come from release-notes/<version>.md when there is one.
if [[ -f "release-notes/$version.md" ]]; then
    notes=(--notes-file "release-notes/$version.md")
else
    notes=(--generate-notes)
fi
gh release create "$tag" "$dmg" "$zip" dist/appcast.xml \
    --repo "$github_repo" --title "$app_name $version" "${notes[@]}"
echo "Published https://github.com/$github_repo/releases/tag/$tag"
