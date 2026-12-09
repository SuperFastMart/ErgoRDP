#!/bin/zsh
# Builds FreeRDP and OpenSSL from source as static libraries (reached through ./vendor/prefix), so the app
# carries its own remote desktop engine and runs on a Mac with nothing else installed.
#
# Needs the Xcode command-line tools and cmake (`brew install cmake`). Takes a few minutes the
# first time; later runs do nothing unless the versions below change.
#
# Only permissively licensed code goes in: FreeRDP and OpenSSL are both Apache 2.0. H.264 is
# decoded with Apple's VideoToolbox rather than FFmpeg, which Homebrew's FreeRDP links and
# which could not be shipped inside an MIT-licensed app.
set -euo pipefail
cd "$(dirname "$0")/.."

openssl_version="3.5.10"
openssl_sha256="809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"
freerdp_version="3.34.2"
freerdp_sha256="257b0a89562166adc3e752a2425a4e26dead741f2eaed8afefb741c8f631d187"
macos_minimum="14.0"
# Both kinds of Mac, in one set of libraries.
archs=(arm64 x86_64)

# Bump when the way these are built changes, so existing checkouts rebuild.
recipe="3"

root="$PWD/vendor"
src="$root/src"
# Both libraries record the folder they were configured for inside the code they produce, and
# OpenSSL looks there at run time for a configuration file and certificates. So they are
# configured for a folder that cannot exist on any Mac (macOS seals /var/empty) and installed
# under vendor/stage instead: the app then carries no trace of the machine that built it, and
# nothing on a user's Mac can sit at a path it trusts.
neutral="/var/empty/ergordp"
stage="$root/stage"
prefix="$stage$neutral"
stamp="$prefix/.built-r$recipe-openssl-$openssl_version-freerdp-$freerdp_version"
jobs="$(sysctl -n hw.ncpu)"

if [[ -f "$stamp" ]]; then
    echo "FreeRDP $freerdp_version and OpenSSL $openssl_version are already built in vendor/prefix"
    exit 0
fi
command -v cmake >/dev/null || { echo "cmake is needed: brew install cmake" >&2; exit 1; }

mkdir -p "$src"

# Downloads a source archive, refuses it unless its checksum matches, and unpacks it.
fetch() {
    local url="$1" sha="$2" archive="$3" folder="$4"
    if [[ ! -f "$src/$archive" ]]; then
        echo "Downloading $archive"
        curl -fsSL -o "$src/$archive" "$url"
    fi
    echo "$sha  $src/$archive" | shasum -a 256 -c - >/dev/null \
        || { echo "checksum mismatch for $archive" >&2; exit 1; }
    rm -rf "$src/$folder"
    tar xzf "$src/$archive" -C "$src"
}

if [[ ! -f "$prefix/lib/libcrypto.a" || ! -f "$prefix/.openssl-r$recipe-$openssl_version" ]]; then
    # Start clean: libraries from an earlier recipe must not be mixed in.
    rm -rf "$stage"
    fetch "https://github.com/openssl/openssl/releases/download/openssl-$openssl_version/openssl-$openssl_version.tar.gz" \
        "$openssl_sha256" "openssl-$openssl_version.tar.gz" "openssl-$openssl_version"
    echo "Building OpenSSL $openssl_version (log: vendor/src/openssl-build.log)"
    (
        # OpenSSL builds for one kind of processor at a time, so: once each, then merged.
        for arch in $archs; do
            rm -rf "$src/openssl-build-$arch" "$src/openssl-stage-$arch"
            mkdir -p "$src/openssl-build-$arch"
            cd "$src/openssl-build-$arch"
            # No loadable modules or engines and no configuration file read on its own: the app
            # must never load code or settings named by a file or an environment variable.
            "$src/openssl-$openssl_version/Configure" "darwin64-$arch-cc" \
                no-shared no-tests no-docs no-apps no-module no-engine no-dso no-autoload-config \
                --prefix="$neutral" --openssldir="$neutral/ssl" "-mmacosx-version-min=$macos_minimum"
            make -j"$jobs" build_libs
            make install_dev DESTDIR="$src/openssl-stage-$arch"
        done
        first="$src/openssl-stage-${archs[1]}$neutral"
        mkdir -p "$prefix/lib"
        cp -R "$first/include" "$prefix/include"
        for arch in $archs; do
            # One set of headers serves both, which only holds while they are identical.
            diff -r "$first/include" "$src/openssl-stage-$arch$neutral/include"
        done
        for library in libssl.a libcrypto.a; do
            slices=()
            for arch in $archs; do slices+=("$src/openssl-stage-$arch$neutral/lib/$library"); done
            lipo -create "${slices[@]}" -output "$prefix/lib/$library"
        done
    ) > "$src/openssl-build.log" 2>&1 || { echo "OpenSSL did not build; see vendor/src/openssl-build.log" >&2; exit 1; }
    touch "$prefix/.openssl-r$recipe-$openssl_version"
fi

fetch "https://github.com/FreeRDP/FreeRDP/archive/refs/tags/$freerdp_version.tar.gz" \
    "$freerdp_sha256" "FreeRDP-$freerdp_version.tar.gz" "FreeRDP-$freerdp_version"
echo "Building FreeRDP $freerdp_version (log: vendor/src/freerdp-build.log)"
(
    # Nothing from Homebrew may leak in: every library found there would become something the
    # app needs at run time.
    rm -rf "$src/freerdp-build"
    cmake -S "$src/FreeRDP-$freerdp_version" -B "$src/freerdp-build" -G "Unix Makefiles" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$neutral" \
        -DCMAKE_OSX_ARCHITECTURES="${(j:;:)archs}" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$macos_minimum" \
        -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local" \
        -DCMAKE_FIND_FRAMEWORK=LAST \
        -DOPENSSL_ROOT_DIR="$prefix" -DOPENSSL_USE_STATIC_LIBS=TRUE \
        -DBUILD_SHARED_LIBS=OFF \
        -DWITH_CLIENT_SDL=OFF -DWITH_CLIENT_MAC=OFF -DWITH_SERVER=OFF -DWITH_SAMPLE=OFF \
        -DWITH_SHADOW=OFF -DWITH_PROXY=OFF -DWITH_PLATFORM_SERVER=OFF \
        -DWITH_X11=OFF -DWITH_FUSE=OFF -DWITH_CUPS=OFF -DWITH_MANPAGES=OFF -DWITH_CCACHE=OFF \
        -DWITH_WINPR_TOOLS=OFF \
        -DWITH_FFMPEG=OFF -DWITH_DSP_FFMPEG=OFF -DWITH_VIDEO_FFMPEG=OFF -DWITH_SWSCALE=OFF \
        -DWITH_OPENH264=OFF -DWITH_APPLE_VIDEOTOOLBOX=ON -DWITH_OPUS=OFF \
        -DWITH_KRB5=OFF -DWITH_PKCS11=OFF \
        -DWITH_JSON_DISABLED=ON -DWITH_AAD=OFF -DWITH_URIPARSER=OFF \
        -DWITH_INTERNAL_MD4=ON -DWITH_INTERNAL_MD5=ON -DWITH_INTERNAL_RC4=ON \
        -DCHANNEL_URBDRC=OFF
    cmake --build "$src/freerdp-build" -j"$jobs"
    DESTDIR="$stage" cmake --install "$src/freerdp-build"
) > "$src/freerdp-build.log" 2>&1 || { echo "FreeRDP did not build; see vendor/src/freerdp-build.log" >&2; exit 1; }

# Package.swift looks in vendor/prefix.
rm -rf "$root/prefix"
ln -s "stage$neutral" "$root/prefix"

touch "$stamp"
echo "Built FreeRDP $freerdp_version and OpenSSL $openssl_version into vendor/prefix"
