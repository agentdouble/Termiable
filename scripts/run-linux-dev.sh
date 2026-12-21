#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if [[ "$(uname -s)" != "Linux" ]]; then
    echo "scripts/run-linux-dev.sh must be executed on a Linux host." >&2
    exit 1
fi

app_bin="$("$ROOT_DIR/scripts/build-linux.sh" --dev)"
app_dir="$(dirname "$app_bin")"

xdg_data="${XDG_DATA_HOME:-$HOME/.local/share}"
dev_profile="${TERMIABLE_DEV_DATA_DIR:-$xdg_data/termiable/dev}"
mkdir -p "$dev_profile"

lock_file="$dev_profile/instance.lock"
if [[ -f "$lock_file" ]]; then
    old_pid="$(tr -d '[:space:]' < "$lock_file" 2>/dev/null || true)"
    if [[ "$old_pid" =~ ^[0-9]+$ ]] && kill -0 "$old_pid" 2>/dev/null; then
        cmdline="$(tr '\0' ' ' < "/proc/$old_pid/cmdline" 2>/dev/null || true)"
        if [[ "$cmdline" == *"Termiable"* ]]; then
            echo "==> Stopping previous Termiable Dev instance (PID $old_pid)..." >&2
            kill -TERM "$old_pid" 2>/dev/null || true
            for _ in {1..40}; do
                if ! kill -0 "$old_pid" 2>/dev/null; then
                    break
                fi
                sleep 0.15
            done
            if kill -0 "$old_pid" 2>/dev/null; then
                kill -KILL "$old_pid" 2>/dev/null || true
            fi
        fi
    fi
fi

log_file="$dev_profile/termiable-dev.log"
export LD_LIBRARY_PATH="$app_dir:${LD_LIBRARY_PATH:-}"

echo "==> Launching Termiable Dev ($app_bin)..." >&2
nohup "$app_bin" --channel dev --data "$dev_profile" >"$log_file" 2>&1 &
new_pid=$!
disown "$new_pid" 2>/dev/null || true

access_json="$dev_profile/Control/access.json"
for _ in {1..50}; do
    if ! kill -0 "$new_pid" 2>/dev/null; then
        echo "Termiable Dev exited during startup. Log output ($log_file):" >&2
        cat "$log_file" >&2 || true
        exit 1
    fi
    if [[ -f "$access_json" ]]; then
        if "$app_dir/mimpli" --config "$access_json" state >/dev/null 2>&1; then
            echo "==> Termiable Dev is running (PID $new_pid, profile: $dev_profile)." >&2
            exit 0
        fi
    fi
    sleep 0.15
done

echo "Termiable Dev started (PID $new_pid), waiting for control socket; check $log_file if unresponsive." >&2
