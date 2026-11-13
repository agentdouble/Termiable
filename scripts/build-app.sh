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
    name=Termish
    identifier=com.agentdouble.termia
else
    name='Termish Dev'
    identifier=com.agentdouble.termish.dev
fi
revision="$(git rev-parse HEAD)"
if [[ -n "$(git status --porcelain)" ]]; then revision+=" (dirty)"; fi

set --
if $universal; then set -- --arch arm64 --arch x86_64; fi
swift build -c release --product Termish "$@" >&2
swift build -c release --product TermishBrowser "$@" >&2
binary_dir="$(swift build -c release --show-bin-path "$@")"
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
mkdir -p "$resources/RemoteSession/bin" "$resources/RemoteSession/zsh"
install -m 755 scripts/remote-session/session.sh scripts/remote-session/shell.sh scripts/remote-session/agent.py scripts/remote-session/bashrc scripts/remote-session/shrc "$resources/RemoteSession/"
install -m 755 scripts/remote-session/bin/codex scripts/remote-session/bin/claude "$resources/RemoteSession/bin/"
install -m 644 scripts/remote-session/zsh/.zshenv scripts/remote-session/zsh/.zprofile scripts/remote-session/zsh/.zshrc scripts/remote-session/zsh/.zlogin "$resources/RemoteSession/zsh/"
ditto scripts/claude-code "$resources/RemoteSession/ClaudeCode"
ditto scripts/shell-integration "$resources/ShellIntegration"
mkdir -p "$resources/AgentIcons"
install -m 644 scripts/assets/agents/codex.pdf scripts/assets/agents/claude.pdf "$resources/AgentIcons/"
install -m 644 scripts/assets/agents/LICENSE.lobe-icons "$resources/AgentIcons/"
ln -s termia-codex "$resources/AgentCommands/termish-codex"
ln -s termia-claude "$resources/AgentCommands/termish-claude"
ln -s termia-codex "$resources/AgentCommands/codex"
ln -s termia-claude "$resources/AgentCommands/claude"
mkdir -p "$staging/icon"
cp scripts/make-icon.swift "$staging/icon/main.swift"
swiftc -O "$staging/icon/main.swift" Sources/Termia/CumulusArt.swift -o "$staging/icon/make-icon" >&2
"$staging/icon/make-icon" "$channel" "$staging/AppIcon.iconset"
iconutil -c icns "$staging/AppIcon.iconset" -o "$resources/AppIcon.icns"
install -m 755 "$binary_dir/Termish" "$candidate/Contents/MacOS/Termish"
install -m 755 "$binary_dir/TermishBrowser" "$candidate/Contents/MacOS/TermishBrowser"
ditto "$binary_dir/Termish_AgentBrowserCore.bundle" "$resources/Termish_AgentBrowserCore.bundle"
plist="$candidate/Contents/Info.plist"
install -m 644 scripts/Info.plist "$plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $name" -c "Set :CFBundleIdentifier $identifier" \
    -c "Add :TermishChannel string $channel" -c "Add :TermishCommit string $revision" "$plist"
strip -x "$candidate/Contents/MacOS/Termish"
strip -x "$candidate/Contents/MacOS/TermishBrowser"
codesign --force --sign - "$candidate/Contents/MacOS/TermishBrowser"
codesign --force --sign - "$candidate"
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
    install_staging="$(mktemp -d /Applications/.termish.XXXXXXXX)"
    ditto "$candidate" "$install_staging/Termish.app"
    codesign --verify --strict "$install_staging/Termish.app"
    replace_bundle "$install_staging/Termish.app" /Applications/Termish.app "$install_staging/previous.app"
    app=/Applications/Termish.app
else
    replace_bundle "$candidate" "$app" "$staging/previous.app"
fi
printf '%s\n' "$app"
