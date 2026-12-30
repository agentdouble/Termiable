#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

channel="dev"
run_smoke=false
run_desktop_smoke=false
run_after=false

while (( $# )); do
    case "$1" in
        --prod) channel="prod" ;;
        --dev) channel="dev" ;;
        --smoke) run_smoke=true ;;
        --desktop-smoke) run_desktop_smoke=true ;;
        --run) run_after=true ;;
        -h|--help)
            echo "Usage: $0 [--prod] [--smoke] [--desktop-smoke] [--run]"
            exit 0
            ;;
        *)
            echo "Unsupported argument: $1" >&2
            echo "Usage: $0 [--prod] [--smoke] [--desktop-smoke] [--run]" >&2
            exit 64
            ;;
    esac
    shift
done

if [[ "$(uname -s)" != "Linux" ]]; then
    echo "scripts/build-linux.sh must be executed on a Linux host (found $(uname -s))." >&2
    exit 1
fi

if [[ "$channel" == "prod" ]]; then
    if [[ "$(git branch --show-current)" != "prod" || -n "$(git status --porcelain)" ]]; then
        echo "Build production from a clean checkout of the prod branch." >&2
        exit 1
    fi
    display_name="Termiable"
    desktop_id="termiable"
else
    display_name="Termiable Dev"
    desktop_id="termiable-dev"
fi

arch="$(uname -m)"
case "$arch" in
    x86_64|amd64) rid="linux-x64" ;;
    aarch64|arm64) rid="linux-arm64" ;;
    *)
        echo "Unsupported Linux CPU architecture: $arch (expected x86_64 or aarch64)." >&2
        exit 1
        ;;
esac

for required_cmd in swift gcc pkg-config dotnet; do
    if ! command -v "$required_cmd" >/dev/null 2>&1; then
        echo "Missing required build tool: '$required_cmd'. See Linux/TESTING.md for setup instructions." >&2
        exit 1
    fi
done

if ! pkg-config --exists gtk4 webkitgtk-6.0; then
    echo "Missing pkg-config development headers for 'gtk4' and/or 'webkitgtk-6.0'. See Linux/TESTING.md." >&2
    exit 1
fi

revision="$(git rev-parse --short HEAD 2>/dev/null || echo "dev")"
if [[ -n "$(git status --porcelain 2>/dev/null || true)" ]]; then
    revision="${revision}-dirty"
fi

if [[ "$channel" == "prod" ]]; then
    output_dir="$ROOT_DIR/dist/linux/stable/$rid"
else
    output_dir="$ROOT_DIR/dist/linux/$rid"
fi

mkdir -p "$output_dir"

echo "==> [1/4] Building Swift VT engine (libMimpliTerminalNative.so)..." >&2
swift build -c release --product MimpliTerminalNative >&2
swift_bin_dir="$(swift build -c release --show-bin-path)"
swift_so="$swift_bin_dir/libMimpliTerminalNative.so"
if [[ ! -f "$swift_so" ]]; then
    echo "Expected Swift shared library not found at $swift_so" >&2
    exit 1
fi

echo "==> [2/4] Compiling GTK4 + Cairo + WebKitGTK 6.0 bridge (libtermiable_linux_native.so)..." >&2
# shellcheck disable=SC2046
gcc -O2 -Wall -Wextra -shared -fPIC \
    $(pkg-config --cflags gtk4 webkitgtk-6.0) \
    "$ROOT_DIR/Linux/Native/termiable_linux_native.c" \
    -o "$output_dir/libtermiable_linux_native.so" \
    $(pkg-config --libs gtk4 webkitgtk-6.0) \
    -lutil -lm

echo "==> [3/4] Publishing Termiable.Linux & Mimpli.Control ($channel, $rid, $revision)..." >&2
dotnet publish "$ROOT_DIR/Linux/Termiable.Linux/Termiable.Linux.csproj" \
    -c Release \
    -r "$rid" \
    --self-contained false \
    -o "$output_dir" \
    "-p:MimpliChannel=$channel" \
    "-p:MimpliRevision=$revision" >&2

dotnet publish "$ROOT_DIR/Windows/Mimpli.Control/Mimpli.Control.csproj" \
    -c Release \
    -r "$rid" \
    --self-contained false \
    -o "$output_dir" \
    "-p:MimpliChannel=$channel" >&2

echo "==> [4/4] Assembling native libraries, CLI symlink, Monolith T icon & desktop entry..." >&2
install -m 755 "$swift_so" "$output_dir/libMimpliTerminalNative.so"

# Copy Swift runtime shared libraries adjacent if swiftc lives outside system ld.so paths
swift_lib_dir="$(dirname "$(dirname "$(command -v swiftc)")")/lib/swift/linux"
if [[ -d "$swift_lib_dir" ]]; then
    cp -a "$swift_lib_dir"/libswift*.so* "$output_dir/" 2>/dev/null || true
    cp -a "$swift_lib_dir"/libBlocksRuntime.so* "$output_dir/" 2>/dev/null || true
    cp -a "$swift_lib_dir"/libdispatch.so* "$output_dir/" 2>/dev/null || true
    cp -a "$swift_lib_dir"/libFoundation*.so* "$output_dir/" 2>/dev/null || true
fi

ln -sf "Mimpli.Control" "$output_dir/mimpli"
chmod +x "$output_dir/Termiable" "$output_dir/Mimpli.Control" "$output_dir/mimpli"

if [[ -d "$output_dir/Shell" ]]; then
    find "$output_dir/Shell" -maxdepth 2 -name "*.sh" -exec chmod +x {} +
fi
if [[ -d "$output_dir/Voice" ]]; then
    find "$output_dir/Voice" -maxdepth 2 \( -name "*.py" -o -name "*.sh" \) -exec chmod +x {} +
fi
if [[ -d "$output_dir/RemoteSession" ]]; then
    find "$output_dir/RemoteSession" -maxdepth 2 \( -name "*.sh" -o -name "agent.py" -o -name "bashrc" -o -name "shrc" \) -exec chmod +x {} +
    if [[ -d "$output_dir/RemoteSession/bin" ]]; then
        chmod +x "$output_dir/RemoteSession/bin/"* 2>/dev/null || true
    fi
fi

# Write Monolith T SVG icon matching channel
if [[ "$channel" == "prod" ]]; then
    cat > "$output_dir/termiable.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" width="512" height="512" viewBox="0 0 1024 1024">
  <defs>
    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#FF8C00"/>
      <stop offset="53%" stop-color="#FF6B04"/>
      <stop offset="100%" stop-color="#FA4606"/>
    </linearGradient>
    <linearGradient id="mark" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#FDFCF8"/>
      <stop offset="100%" stop-color="#F6F5EE"/>
    </linearGradient>
  </defs>
  <rect x="64" y="64" width="896" height="896" rx="200" fill="url(#bg)"/>
  <g transform="translate(512, 506)">
    <rect x="-254" y="-226" width="508" height="132" fill="url(#mark)"/>
    <polygon points="74,-94 -74,-8 -74,232 74,146" fill="url(#mark)"/>
  </g>
</svg>
EOF
else
    cat > "$output_dir/termiable.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" width="512" height="512" viewBox="0 0 1024 1024">
  <defs>
    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#1D1D24"/>
      <stop offset="53%" stop-color="#131318"/>
      <stop offset="100%" stop-color="#0C0C10"/>
    </linearGradient>
    <linearGradient id="mark" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#FF9A0E"/>
      <stop offset="100%" stop-color="#FA4D0B"/>
    </linearGradient>
  </defs>
  <rect x="64" y="64" width="896" height="896" rx="200" fill="url(#bg)"/>
  <g transform="translate(512, 488)">
    <rect x="-254" y="-226" width="508" height="132" fill="url(#mark)"/>
    <polygon points="74,-94 -74,-8 -74,232 74,146" fill="url(#mark)"/>
  </g>
  <rect x="434" y="840" width="156" height="46" rx="12" fill="#FFFFFF" fill-opacity="0.09" stroke="#FFFFFF" stroke-opacity="0.18" stroke-width="2"/>
  <text x="512" y="872" text-anchor="middle" font-family="monospace" font-weight="700" font-size="26" letter-spacing="4" fill="#FAFAF4">DEV</text>
</svg>
EOF
fi

cat > "$output_dir/${desktop_id}.desktop" <<EOF
[Desktop Entry]
Version=1.0
Type=Application
Name=$display_name
GenericName=AI-Native Terminal & Agent Workspace
Comment=Multi-machine POSIX & SSH tmux terminals, CTO Orchestrator, Chatable, Chrome MCP, File Explorer & Git Diff
Exec="$output_dir/Termiable" --channel $channel
Icon=$output_dir/termiable.svg
Terminal=false
Categories=System;TerminalEmulator;Development;IDE;
Keywords=terminal;shell;ssh;tmux;cto;codex;claude;agy;opencode;pi;git;agent;
StartupNotify=true
StartupWMClass=Termiable
EOF
cp -f "$ROOT_DIR/Linux/termiable.desktop" "$output_dir/termiable.desktop"

run_cli_smoke() {
    echo "==> Running CLI & shared-library smoke checks..." >&2
    export LD_LIBRARY_PATH="$output_dir:${LD_LIBRARY_PATH:-}"
    "$output_dir/Termiable" --version >&2
    "$output_dir/mimpli" tools >/dev/null
    if ldd "$output_dir/libtermiable_linux_native.so" | grep -q "not found"; then
        echo "Unresolved dynamic dependency in libtermiable_linux_native.so:" >&2
        ldd "$output_dir/libtermiable_linux_native.so" >&2
        exit 1
    fi
    if ldd "$output_dir/libMimpliTerminalNative.so" | grep -q "not found"; then
        echo "Unresolved dynamic dependency in libMimpliTerminalNative.so:" >&2
        ldd "$output_dir/libMimpliTerminalNative.so" >&2
        exit 1
    fi
    echo "==> CLI & shared-library smoke checks passed." >&2
}

run_gui_desktop_smoke() {
    echo "==> Running disposable GUI desktop smoke journey..." >&2
    export LD_LIBRARY_PATH="$output_dir:${LD_LIBRARY_PATH:-}"
    local smoke_root
    smoke_root="$(mktemp -d /tmp/termiable-linux-smoke.XXXXXX)"
    local smoke_data="$smoke_root/data"
    local smoke_shots="$smoke_root/screenshots"
    local smoke_proj="$smoke_root/demo-project"
    mkdir -p "$smoke_data" "$smoke_shots" "$smoke_proj"
    git -C "$smoke_proj" init -q

    local launcher=()
    if [[ -z "${WAYLAND_DISPLAY:-}" && -z "${DISPLAY:-}" ]]; then
        if command -v xvfb-run >/dev/null 2>&1; then
            launcher=(env GDK_BACKEND=x11 GSK_RENDERER=cairo xvfb-run -a -s "-screen 0 1440x900x24")
        else
            rm -rf "$smoke_root"
            echo "Neither WAYLAND_DISPLAY nor DISPLAY is active and xvfb-run is not installed." >&2
            exit 1
        fi
    fi

    TERMIABLE_SCREENSHOT_DIR="$smoke_shots" \
        "${launcher[@]}" "$output_dir/Termiable" --channel "$channel" --data "$smoke_data" \
        >"$smoke_root/termiable.log" 2>&1 &
    local app_pid=$!

    local cfg="$smoke_data/Control/access.json"
    local waited=0
    while [[ ! -f "$cfg" ]]; do
        if ! kill -0 "$app_pid" 2>/dev/null; then
            cat "$smoke_root/termiable.log" >&2 || true
            rm -rf "$smoke_root"
            echo "Termiable exited prematurely during desktop smoke startup." >&2
            exit 1
        fi
        sleep 0.25
        waited=$((waited + 1))
        if (( waited > 60 )); then
            kill "$app_pid" 2>/dev/null || true
            cat "$smoke_root/termiable.log" >&2 || true
            rm -rf "$smoke_root"
            echo "Timed out waiting for Control/access.json in desktop smoke test." >&2
            exit 1
        fi
    done

    "$output_dir/mimpli" --config "$cfg" state >/dev/null
    "$output_dir/mimpli" --config "$cfg" call project_attach "{\"path\":\"$smoke_proj\"}" >/dev/null
    local cto_tab_id
    cto_tab_id="$("$output_dir/mimpli" --config "$cfg" call cto_state "{}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["tab_id"])')"
    "$output_dir/mimpli" --config "$cfg" call cto_project_list "{\"tab_id\":\"$cto_tab_id\"}" >/dev/null
    "$output_dir/mimpli" --config "$cfg" call cto_worker_list "{\"tab_id\":\"$cto_tab_id\"}" >/dev/null
    for v in cto settings projects; do
        "$output_dir/mimpli" --config "$cfg" call view "{\"view\":\"$v\"}" >/dev/null
        sleep 0.25
    done

    kill -TERM "$app_pid" 2>/dev/null || true
    wait "$app_pid" 2>/dev/null || true
    rm -rf "$smoke_root"
    echo "==> Disposable GUI desktop smoke journey passed." >&2
}

if $run_smoke || $run_desktop_smoke; then
    run_cli_smoke
fi

if $run_desktop_smoke; then
    run_gui_desktop_smoke
fi

if $run_after; then
    export LD_LIBRARY_PATH="$output_dir:${LD_LIBRARY_PATH:-}"
    nohup "$output_dir/Termiable" --channel "$channel" >/dev/null 2>&1 &
    disown || true
fi

printf '%s\n' "$output_dir/Termiable"
