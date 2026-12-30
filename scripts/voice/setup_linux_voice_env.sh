#!/usr/bin/env bash
set -euo pipefail

VENV_DIR="${TERMISH_LINUX_VOICE_VENV:-$HOME/.local/share/termish/linux-voice-venv}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

mkdir -p "$(dirname "$VENV_DIR")"

if command -v uv >/dev/null 2>&1; then
    echo "[voice-linux] Création de l'environnement Python dans ${VENV_DIR} via uv…"
    if [[ ! -x "$VENV_DIR/bin/python" ]]; then
        uv venv "$VENV_DIR"
    fi
    uv pip install --python "$VENV_DIR/bin/python" "faster-whisper>=1.1" "numpy>=1.26,<3"
else
    echo "[voice-linux] Création de l'environnement Python dans ${VENV_DIR} via python3 -m venv…"
    if [[ ! -x "$VENV_DIR/bin/python" ]]; then
        python3 -m venv "$VENV_DIR"
    fi
    "$VENV_DIR/bin/pip" install --upgrade pip
    "$VENV_DIR/bin/pip" install "faster-whisper>=1.1" "numpy>=1.26,<3"
fi

echo "[voice-linux] Vérification du démon vocal Linux :"
"$VENV_DIR/bin/python" "$SCRIPT_DIR/linux_voice_daemon.py" --probe
