#!/bin/zsh
# Runs the unit tests.
# With only the Xcode command-line tools installed (no full Xcode), Swift Testing is present
# but not on the default search paths, so point the compiler and linker at it.
set -euo pipefail
cd "$(dirname "$0")/.."

flags=()
developer_dir="$(xcode-select -p)"
if [[ "$developer_dir" == */CommandLineTools ]]; then
    frameworks="$developer_dir/Library/Developer/Frameworks"
    libraries="$developer_dir/Library/Developer/usr/lib"
    flags=(
        -Xswiftc -F -Xswiftc "$frameworks"
        -Xswiftc -plugin-path -Xswiftc "$developer_dir/usr/lib/swift/host/plugins/testing"
        -Xlinker -F -Xlinker "$frameworks"
        -Xlinker -rpath -Xlinker "$frameworks"
        -Xlinker -rpath -Xlinker "$libraries"
    )
fi

swift test "${flags[@]}" "$@"
