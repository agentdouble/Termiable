#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

channel=dev
universal=false
install_prod=false
while (( $# )); do
    case "$1" in
        --prod) channel=prod ;;
        --universal) universal=true ;;
        --install) install_prod=true ;;
        *) echo "Usage: $0 [--universal] [--prod [--install]]" >&2; exit 64 ;;
    esac
    shift
done

if $install_prod && [[ "$channel" != prod ]]; then
    echo "--install requires --prod." >&2
    exit 64
fi

if [[ "$channel" == prod ]]; then
    if [[ "$(git branch --show-current)" != prod || -n "$(git status --porcelain)" ]]; then
        echo "Build production from a clean checkout of the prod branch." >&2
        exit 1
    fi
    name=Termiable
    identifier=com.agentdouble.termia
else
    name='Termiable Dev'
    identifier=com.agentdouble.termish.dev
fi
# A configured stable identity keeps Keychain & macOS TCC permissions (Screen Recording,
# Accessibility, Microphone) valid across rebuilds. Auto-detect a local Apple certificate
# when available, falling back to ad-hoc signing only if none is installed.
if [[ -n "${MIMPLI_CODE_SIGN_IDENTITY+x}" ]]; then
    sign_identity="$MIMPLI_CODE_SIGN_IDENTITY"
else
    detected_identity="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/"Apple Development:/{print $2; exit}')"
    if [[ -z "$detected_identity" ]]; then
        detected_identity="$(security find-identity -v -p codesigning 2>/dev/null \
            | awk -F'"' '/"Developer ID Application:/{print $2; exit}')"
    fi
    sign_identity="${detected_identity:--}"
fi
sign_code() { codesign --force --sign "$sign_identity" --timestamp=none "$@"; }

revision="$(git rev-parse HEAD)"
if [[ -n "$(git status --porcelain)" ]]; then revision+=" (dirty)"; fi

set --
# SwiftPM's Apple product directory can also be written by a single-architecture
# test build. Keep bundle products separate throughout compilation and packaging.
build_kind="native-$(uname -m)"
if $universal; then
    set -- --arch arm64 --arch x86_64
    build_kind=universal
fi
set -- --scratch-path "$PWD/.build/app-$build_kind" "$@"
if $universal; then python3 scripts/prepare-chromium.py --universal >&2
else python3 scripts/prepare-chromium.py >&2; fi
swift build -c release "$@" >&2
binary_dir="$(swift build -c release --show-bin-path "$@")"
"$binary_dir/MimpliChromiumHelper" --check-bridge
if $universal; then
    for product in Mimpli MimpliBrowser MimpliControl MimpliChromiumHelper; do
        for architecture in arm64 x86_64; do
            lipo "$binary_dir/$product" -verify_arch "$architecture"
        done
    done
fi
dist="$PWD/dist"
app="$dist/$name.app"
mkdir -p "$dist"
staging="$(mktemp -d "$dist/.build.XXXXXXXX")"
install_staging=
cleanup() {
    rm -rf "$staging"
    if [[ -n "$install_staging" ]]; then rm -rf "$install_staging"; fi
}
trap cleanup EXIT

candidate="$staging/$name.app"
resources="$candidate/Contents/Resources"
mkdir -p "$candidate/Contents/MacOS" "$resources" "$staging/AppIcon.iconset"
ditto scripts/agent-commands "$resources/AgentCommands"
ditto scripts/claude-code "$resources/ClaudeCode"
ditto scripts/voice "$resources/Voice"
ditto skills "$resources/Skills"
mkdir -p "$resources/RemoteSession/bin" "$resources/RemoteSession/zsh" "$resources/RemoteSession/rpc"
install -m 755 scripts/remote-session/session.sh scripts/remote-session/shell.sh scripts/remote-session/agent.py scripts/remote-session/bashrc scripts/remote-session/shrc "$resources/RemoteSession/"
install -m 644 scripts/remote-session/rpc/*.py "$resources/RemoteSession/rpc/"
install -m 755 scripts/remote-session/bin/codex scripts/remote-session/bin/claude scripts/remote-session/bin/agy scripts/remote-session/bin/opencode scripts/remote-session/bin/pi scripts/remote-session/bin/cta scripts/remote-session/bin/cto "$resources/RemoteSession/bin/"
install -m 644 scripts/remote-session/zsh/.zshenv scripts/remote-session/zsh/.zprofile scripts/remote-session/zsh/.zshrc scripts/remote-session/zsh/.zlogin "$resources/RemoteSession/zsh/"
ditto scripts/claude-code "$resources/RemoteSession/ClaudeCode"
ditto scripts/shell-integration "$resources/ShellIntegration"
mkdir -p "$resources/AgentIcons"
install -m 644 scripts/assets/agents/codex.pdf scripts/assets/agents/claude.pdf scripts/assets/agents/agy.pdf scripts/assets/agents/opencode.pdf scripts/assets/agents/pi.pdf "$resources/AgentIcons/"
install -m 644 scripts/assets/agents/LICENSE.lobe-icons "$resources/AgentIcons/"
# Previous explicit launcher names remain aliases for existing workflows.
for provider in codex claude agy opencode pi; do
    for alias in "$provider" "termia-$provider" "termish-$provider"; do
        ln -s "mimpli-$provider" "$resources/AgentCommands/$alias"
    done
done
mkdir -p "$staging/icon"
cp scripts/make-icon.swift "$staging/icon/main.swift"
swiftc -O "$staging/icon/main.swift" -o "$staging/icon/make-icon" >&2
"$staging/icon/make-icon" "$channel" "$staging/AppIcon.iconset"
iconutil -c icns "$staging/AppIcon.iconset" -o "$resources/AppIcon.icns"
install -m 755 "$binary_dir/Mimpli" "$candidate/Contents/MacOS/Termiable"
install -m 755 "$binary_dir/MimpliBrowser" "$candidate/Contents/MacOS/MimpliBrowser"
install -m 755 "$binary_dir/MimpliControl" "$candidate/Contents/MacOS/MimpliControl"
ditto "$binary_dir/Mimpli_AgentBrowserCore.bundle" "$resources/Mimpli_AgentBrowserCore.bundle"
ditto "$binary_dir/Mimpli_ChromiumBrowser.bundle" "$resources/Mimpli_ChromiumBrowser.bundle"
frameworks="$candidate/Contents/Frameworks"
ditto ".build/chromium/runtime/Chromium Embedded Framework.framework" "$frameworks/Chromium Embedded Framework.framework"
for library in "$frameworks/Chromium Embedded Framework.framework/Libraries/"*.dylib; do
    sign_code "$library"
done
sign_code "$frameworks/Chromium Embedded Framework.framework"
chromium_helper="$frameworks/Mimpli Chromium Helper.app"
mkdir -p "$chromium_helper/Contents/MacOS"
install -m 755 "$binary_dir/MimpliChromiumHelper" "$chromium_helper/Contents/MacOS/MimpliChromiumHelper"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $identifier.chromium.helper" \
    -c 'Add :CFBundleExecutable string MimpliChromiumHelper' -c 'Add :CFBundlePackageType string APPL' \
    -c 'Add :CFBundleName string Mimpli Chromium Helper' -c 'Add :LSUIElement bool true' \
    -c 'Add :LSMinimumSystemVersion string 13.0' "$chromium_helper/Contents/Info.plist" >&2
mkdir -p "$resources/Chromium"
install -m 644 .build/chromium/sdk/LICENSE.txt "$resources/Chromium/LICENSE.txt"
install -m 644 .build/chromium/sdk/CREDITS.html "$resources/Chromium/CREDITS.html"
strip -x "$chromium_helper/Contents/MacOS/MimpliChromiumHelper"
sign_code "$chromium_helper/Contents/MacOS/MimpliChromiumHelper"
sign_code "$chromium_helper"
plist="$candidate/Contents/Info.plist"
install -m 644 scripts/Info.plist "$plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $name" -c "Set :CFBundleDisplayName $name" -c "Set :CFBundleIdentifier $identifier" \
    -c "Add :TermishChannel string $channel" -c "Add :TermishCommit string $revision" "$plist"
strip -x "$candidate/Contents/MacOS/Termiable"
strip -x "$candidate/Contents/MacOS/MimpliBrowser"
strip -x "$candidate/Contents/MacOS/MimpliControl"
if $universal; then
    for product in Termiable MimpliBrowser MimpliControl; do
        for architecture in arm64 x86_64; do
            lipo "$candidate/Contents/MacOS/$product" -verify_arch "$architecture"
        done
    done
fi
sign_code "$candidate/Contents/MacOS/MimpliBrowser"
sign_code "$candidate/Contents/MacOS/MimpliControl"
sign_code "$candidate"
codesign --verify --strict "$candidate"

replace_bundle() {
    local incoming="$1" destination="$2" backup="$3"
    if [[ -e "$destination" ]]; then mv "$destination" "$backup" || return 1; fi
    if ! mv "$incoming" "$destination"; then
        if [[ -e "$backup" ]] && ! mv "$backup" "$destination"; then
            echo "Previous bundle is still at $backup" >&2
            trap - EXIT
        fi
        return 1
    fi
}
if $install_prod; then
    install_staging="$(mktemp -d /Applications/.termiable.XXXXXXXX)"
    ditto "$candidate" "$install_staging/Termiable.app"
    codesign --verify --strict "$install_staging/Termiable.app"
    replace_bundle "$install_staging/Termiable.app" /Applications/Termiable.app "$install_staging/previous.app"
    app=/Applications/Termiable.app
else
    replace_bundle "$candidate" "$app" "$staging/previous.app"
fi
printf '%s\n' "$app"
