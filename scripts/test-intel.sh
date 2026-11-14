#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Current ARM-only SwiftPM test helpers cannot load an Intel bundle. Compile with
# the installed toolchain, then run each XCTest bundle with Apple's Intel runner.
scratch="$PWD/.build/tests-x86_64"
# Native app builds may have prepared only the host architecture.
if [[ -f .build/chromium/libcef_dll_wrapper.a ]] && ! lipo .build/chromium/libcef_dll_wrapper.a -verify_arch x86_64 2>/dev/null; then
    python3 scripts/prepare-chromium.py --universal >&2
fi
set -- -c release --arch x86_64 --scratch-path "$scratch" -Xswiftc -enable-testing
swift build --build-tests "$@" >&2
binary_dir="$(swift build --show-bin-path "$@")"
runner="$(xcrun --find xctest)"
found=false
for bundle in "$binary_dir/"*Tests.xctest; do
    [[ -d "$bundle" ]] || continue
    found=true
    name="$(basename "$bundle" .xctest)"
    lipo "$bundle/Contents/MacOS/$name" -verify_arch x86_64
    arch -x86_64 "$runner" "$bundle"
done
if ! $found; then
    echo "No Intel XCTest bundles found in $binary_dir." >&2
    exit 1
fi
