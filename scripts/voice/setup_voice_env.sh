#!/bin/bash
set -euo pipefail

VENV_DIR="${TERMISH_VOICE_VENV:-$HOME/.local/share/termish/voice-venv}"
MODELS_DIR="${TERMISH_VOICE_MODELS:-$HOME/.local/share/termish/voice-models/kokoro}"
KOKORO_MODEL="$MODELS_DIR/kokoro-v1.0.onnx"
KOKORO_VOICES="$MODELS_DIR/voices-v1.0.bin"

UV_BIN="$(command -v uv || echo "$HOME/.local/bin/uv")"
if [[ ! -x "$UV_BIN" ]]; then
    echo "uv est introuvable. Installe uv (https://docs.astral.sh/uv/) puis relance." >&2
    exit 1
fi

mkdir -p "$(dirname "$VENV_DIR")" "$MODELS_DIR"

if [[ ! -x "$VENV_DIR/bin/python" ]]; then
    echo "[voice] Création de l'environnement Python 3.12 dans ${VENV_DIR}…"
    "$UV_BIN" venv --python 3.12 "$VENV_DIR"
fi

echo "[voice] Installation de silero-vad, kokoro-onnx, mlx-whisper, mlx-audio et dépendances audio…"
"$UV_BIN" pip install --python "$VENV_DIR/bin/python" \
    "numpy>=1.26,<3" \
    "soundfile>=0.12" \
    "onnxruntime>=1.19" \
    "silero-vad>=6.0" \
    "kokoro-onnx>=0.5" \
    "espeakng-loader>=0.2" \
    "mlx-whisper>=0.4" \
    "mlx-audio>=0.6.13"

echo "[voice] Téléchargement de la voix naturelle et de la dictée (environ 5 Go la première fois)…"
"$VENV_DIR/bin/python" - <<'PY'
from huggingface_hub import snapshot_download
for repo in ("mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit", "mlx-community/whisper-large-v3-turbo"):
    snapshot_download(repo)
PY

if [[ ! -f "$KOKORO_MODEL" ]]; then
    echo "[voice] Téléchargement de Kokoro 82M (kokoro-v1.0.onnx)…"
    curl -fsSL -L -o "$KOKORO_MODEL.tmp" \
        "https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/kokoro-v1.0.onnx"
    mv "$KOKORO_MODEL.tmp" "$KOKORO_MODEL"
fi

if [[ ! -f "$KOKORO_VOICES" ]]; then
    echo "[voice] Téléchargement des voix Kokoro (voices-v1.0.bin)…"
    curl -fsSL -L -o "$KOKORO_VOICES.tmp" \
        "https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/voices-v1.0.bin"
    mv "$KOKORO_VOICES.tmp" "$KOKORO_VOICES"
fi

echo "[voice] Vérification rapide du moteur vocal local…"
"$VENV_DIR/bin/python" - "$KOKORO_MODEL" "$KOKORO_VOICES" <<'PY'
import sys
import numpy as np
import onnxruntime as ort
from silero_vad import load_silero_vad
from kokoro_onnx import Kokoro

vad = load_silero_vad(onnx=True)
print("[voice] Silero VAD ONNX OK")
kokoro = Kokoro(sys.argv[1], sys.argv[2])
samples, sr = kokoro.create("Bonjour, je suis prêt.", voice="ff_siwis", speed=1.05, lang="fr-fr")
print(f"[voice] Kokoro 82M OK ({len(samples)} samples @ {sr} Hz, {len(samples)/sr:.2f}s)")
import mlx_whisper
import mlx_audio.tts.utils
print("[voice] mlx-whisper et mlx-audio OK")
PY

echo "[voice] Moteur vocal local prêt."
