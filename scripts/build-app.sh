#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

architectures=()
case "${1:-}" in
    "") ;;
    --universal) architectures=(--arch arm64 --arch x86_64) ;;
    *) echo "Usage: $0 [--universal]" >&2; exit 64 ;;
esac

swift build -c release --product Termia "${architectures[@]}"
binary_dir="$(swift build -c release --show-bin-path "${architectures[@]}")"
dist="$PWD/dist"
app="$dist/Termia.app"
mkdir -p "$dist"
staging="$(mktemp -d "$dist/.build.XXXXXXXX")"
trap 'rm -rf "$staging"' EXIT

candidate="$staging/Termia.app"
mkdir -p "$candidate/Contents/MacOS" "$candidate/Contents/Resources"
ditto scripts/agent-commands "$candidate/Contents/Resources/AgentCommands"
ditto scripts/claude-code "$candidate/Contents/Resources/ClaudeCode"
install -m 755 "$binary_dir/Termia" "$candidate/Contents/MacOS/Termia"
install -m 644 scripts/Info.plist "$candidate/Contents/Info.plist"
strip -x "$candidate/Contents/MacOS/Termia"
codesign --force --sign - "$candidate"
codesign --verify --strict "$candidate"

if [[ -e "$app" ]]; then
    mv "$app" "$staging/previous.app"
fi
if ! mv "$candidate" "$app"; then
    if [[ -e "$staging/previous.app" ]]; then
        mv "$staging/previous.app" "$app" || trap - EXIT
    fi
    exit 1
fi
echo "$app"
