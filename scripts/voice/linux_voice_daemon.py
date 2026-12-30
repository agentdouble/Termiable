#!/usr/bin/env python3
"""Persistent Linux NDJSON voice dictation daemon for Termiable CTO mode.

Speaks the shared Termiable.Core.Voice.VoiceWire protocol over stdin/stdout:
  Request:  {"op":"start","language":"fr","prompt":"..."} | {"op":"stop"} | {"op":"cancel"}
  Events:   recording | level | transcribing | transcript | cancelled | failed

Audio capture uses native Linux tools without exotic build dependencies:
  pw-record (PipeWire) -> parecord (PulseAudio) -> arecord (ALSA) -> ffmpeg.

Local speech-to-text uses whichever local backend is installed:
  faster-whisper (Python CTranslate2) -> whisper-cli / whisper-cpp -> openai-whisper.

Also supports:
  --probe              Print JSON capability report and exit 0.
  transcribe <file.wav> Transcribe a 16 kHz mono WAV file and print JSON.
"""

from __future__ import annotations

import array
import importlib.util
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
import wave
from pathlib import Path
from typing import Optional

SAMPLE_RATE = 16000
CHANNELS = 1
SAMPLE_WIDTH = 2  # 16-bit signed PCM little-endian
CHUNK_BYTES = 2048  # ~64 ms @ 16 kHz mono s16le

DEFAULT_FASTER_WHISPER_MODEL = os.environ.get("TERMISH_LINUX_WHISPER_MODEL", "small")

WHISPER_PHANTOMS = (
    "amara.org",
    "sous-titrage",
    "sous-titres réalisés",
    "sous-titres par",
    "merci d'avoir regardé",
    "abonnez-vous",
)

_emit_lock = threading.Lock()


def emit(payload: dict) -> None:
    line = json.dumps(payload, ensure_ascii=False) + "\n"
    with _emit_lock:
        sys.stdout.write(line)
        sys.stdout.flush()


def find_recorder() -> tuple[Optional[str], list[str]]:
    if pw := shutil.which("pw-record"):
        return "pw-record", [pw, "--format", "s16", "--rate", str(SAMPLE_RATE), "--channels", "1", "-"]
    if pa := shutil.which("parecord"):
        return "parecord", [pa, "--format=s16le", f"--rate={SAMPLE_RATE}", "--channels=1", "--raw"]
    if al := shutil.which("arecord"):
        return "arecord", [al, "-q", "-f", "S16_LE", "-r", str(SAMPLE_RATE), "-c", "1", "-t", "raw"]
    if ff := shutil.which("ffmpeg"):
        return "ffmpeg", [ff, "-loglevel", "error", "-f", "pulse", "-i", "default", "-ac", "1", "-ar", str(SAMPLE_RATE), "-f", "s16le", "pipe:1"]
    return None, []


def find_whisper_cpp_model() -> Optional[str]:
    env_model = os.environ.get("TERMISH_WHISPER_GGML_MODEL")
    if env_model and os.path.isfile(env_model):
        return env_model
    home = Path.home()
    candidates = [
        home / ".local" / "share" / "termiable" / "models" / "ggml-large-v3-turbo-q5_0.bin",
        home / ".local" / "share" / "termiable" / "models" / "ggml-small.bin",
        home / ".local" / "share" / "termish" / "voice-models" / "ggml-large-v3-turbo-q5_0.bin",
        home / ".local" / "share" / "termish" / "voice-models" / "ggml-small.bin",
    ]
    for path in candidates:
        if path.is_file():
            return str(path)
    return None


def detect_stt_backend() -> tuple[Optional[str], Optional[str]]:
    if importlib.util.find_spec("faster_whisper") is not None:
        return "faster-whisper", DEFAULT_FASTER_WHISPER_MODEL
    for bin_name in ("whisper-cli", "whisper-cpp"):
        if shutil.which(bin_name):
            model = find_whisper_cpp_model()
            if model:
                return bin_name, os.path.basename(model)
    if importlib.util.find_spec("whisper") is not None:
        return "openai-whisper", DEFAULT_FASTER_WHISPER_MODEL
    return None, None


def probe() -> dict:
    rec_name, _ = find_recorder()
    stt_name, model_name = detect_stt_backend()
    ready = bool(rec_name and stt_name)
    if ready:
        summary = f"Dictée locale prête ({rec_name} + {stt_name} · {model_name})."
    elif not rec_name and not stt_name:
        summary = "Installez un outil audio (pipewire/alsa) et lancez setup_linux_voice_env.sh."
    elif not rec_name:
        summary = "Aucun outil d'enregistrement audio trouvé (pw-record, parecord, arecord ou ffmpeg)."
    else:
        summary = "Aucun moteur STT local détecté. Lancez setup_linux_voice_env.sh pour installer faster-whisper."
    return {
        "ready": ready,
        "recorder": rec_name,
        "stt_backend": stt_name,
        "model": model_name,
        "summary": summary,
    }


def _normalized_words(text: str) -> list[str]:
    folded = unicodedata.normalize("NFKC", text).lower()
    return re.findall(r"\w+", folded)


def _is_prompt_echo(text: str, prompt: str) -> bool:
    if not prompt:
        return False
    words = _normalized_words(text)
    if len(words) < 4:
        return False
    prompt_words = " " + " ".join(_normalized_words(prompt)) + " "
    return (" " + " ".join(words) + " ") in prompt_words


def clean_transcript(raw_text: str, prompt: str = "") -> str:
    text = re.sub(r"\s+", " ", (raw_text or "")).strip()
    if not text:
        return ""
    lowered = text.lower().replace("’", "'")
    if len(text) < 90 and any(p in lowered for p in WHISPER_PHANTOMS):
        return ""
    if _is_prompt_echo(text, prompt):
        return ""
    # Collapse degenerate repeated 1..4 word loops from Whisper on background noise
    words = text.split(" ")
    if len(words) >= 8:
        for n in range(1, 5):
            if len(words) >= n * 4:
                tail = [w.lower().strip(".,!?;:") for w in words[-n:]]
                repeats = 1
                pos = len(words) - 2 * n
                while pos >= 0 and [w.lower().strip(".,!?;:") for w in words[pos : pos + n]] == tail:
                    repeats += 1
                    pos -= n
                if repeats >= 4:
                    words = words[: pos + 2 * n]
                    text = " ".join(words).strip()
                    break
    return text


def compute_rms_level(pcm_chunk: bytes) -> float:
    if len(pcm_chunk) < 2:
        return 0.0
    usable = len(pcm_chunk) - (len(pcm_chunk) % 2)
    samples = array.array("h")
    samples.frombytes(pcm_chunk[:usable])
    if sys.byteorder != "little":
        samples.byteswap()
    if not samples:
        return 0.0
    acc = sum(s * s for s in samples)
    rms = math.sqrt(acc / len(samples)) / 32768.0
    return min(1.0, max(0.0, rms * 3.8))


def write_wav(path: str, pcm_bytes: bytes) -> None:
    usable = len(pcm_bytes) - (len(pcm_bytes) % 2)
    with wave.open(path, "wb") as wf:
        wf.setnchannels(CHANNELS)
        wf.setsampwidth(SAMPLE_WIDTH)
        wf.setframerate(SAMPLE_RATE)
        wf.writeframes(pcm_bytes[:usable])


class LocalTranscriber:
    def __init__(self) -> None:
        self._faster_model = None
        self._openai_model = None

    def transcribe_wav(self, wav_path: str, language: str = "fr", prompt: str = "") -> tuple[str, str]:
        backend, model_name = detect_stt_backend()
        if not backend:
            raise RuntimeError(
                "Aucun moteur STT local installé. Lancez scripts/voice/setup_linux_voice_env.sh."
            )

        if backend == "faster-whisper":
            from faster_whisper import WhisperModel

            if self._faster_model is None:
                device = os.environ.get("TERMISH_LINUX_WHISPER_DEVICE", "auto")
                compute = os.environ.get("TERMISH_LINUX_WHISPER_COMPUTE", "int8")
                try:
                    self._faster_model = WhisperModel(model_name, device=device, compute_type=compute)
                except Exception:
                    self._faster_model = WhisperModel(model_name, device="cpu", compute_type="int8")

            segments, _ = self._faster_model.transcribe(
                wav_path,
                language=language or "fr",
                initial_prompt=prompt or None,
                vad_filter=True,
                beam_size=1,
                condition_on_previous_text=False,
            )
            parts = []
            for seg in segments:
                txt = (seg.text or "").strip()
                if txt and getattr(seg, "no_speech_prob", 0.0) <= 0.8:
                    parts.append(txt)
            return clean_transcript(" ".join(parts), prompt), f"faster-whisper ({model_name})"

        if backend in ("whisper-cli", "whisper-cpp"):
            exe = shutil.which(backend)
            ggml = find_whisper_cpp_model()
            if not exe or not ggml:
                raise RuntimeError("Modèle GGML introuvable pour whisper-cli.")
            cmd = [exe, "-m", ggml, "-f", wav_path, "-l", language or "fr", "-nt", "--no-prints"]
            if prompt:
                cmd.extend(["--prompt", prompt])
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=60, check=False)
            if proc.returncode != 0:
                raise RuntimeError(proc.stderr.strip() or f"{backend} a échoué (code {proc.returncode}).")
            return clean_transcript(proc.stdout, prompt), backend

        if backend == "openai-whisper":
            import whisper

            if self._openai_model is None:
                self._openai_model = whisper.load_model(model_name)
            res = self._openai_model.transcribe(
                wav_path,
                language=language or "fr",
                initial_prompt=prompt or None,
                condition_on_previous_text=False,
                fp16=False,
            )
            return clean_transcript(res.get("text", ""), prompt), f"openai-whisper ({model_name})"

        raise RuntimeError("Aucun moteur STT local disponible.")


class DictationSession:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._proc: Optional[subprocess.Popen] = None
        self._reader_thread: Optional[threading.Thread] = None
        self._pcm = bytearray()
        self._active = False
        self._cancelled = False
        self._language = "fr"
        self._prompt = ""
        self._transcriber = LocalTranscriber()

    def start(self, language: str, prompt: str) -> None:
        with self._lock:
            if self._active:
                return
            rec_name, rec_cmd = find_recorder()
            if not rec_name:
                emit({"event": "failed", "message": "Aucun outil audio Linux détecté (pw-record, parecord, arecord ou ffmpeg)."})
                return
            stt_name, _ = detect_stt_backend()
            if not stt_name:
                emit({"event": "failed", "message": "Dictée non configurée : lancez scripts/voice/setup_linux_voice_env.sh."})
                return

            self._pcm = bytearray()
            self._active = True
            self._cancelled = False
            self._language = language or "fr"
            self._prompt = prompt or ""

            try:
                self._proc = subprocess.Popen(
                    rec_cmd,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                )
            except Exception as exc:
                self._active = False
                self._proc = None
                emit({"event": "failed", "message": f"Impossible de démarrer {rec_name} : {exc}"})
                return

            emit({"event": "recording"})
            self._reader_thread = threading.Thread(target=self._read_loop, daemon=True)
            self._reader_thread.start()

    def _read_loop(self) -> None:
        proc = self._proc
        if proc is None or proc.stdout is None:
            return
        last_level_emit = 0.0
        while True:
            chunk = proc.stdout.read(CHUNK_BYTES)
            if not chunk:
                break
            with self._lock:
                if not self._active:
                    break
                self._pcm.extend(chunk)
            now = time.monotonic()
            if now - last_level_emit >= 0.065:
                last_level_emit = now
                emit({"event": "level", "value": round(compute_rms_level(chunk), 3)})

    def stop(self) -> None:
        with self._lock:
            if not self._active:
                return
            self._active = False
            proc = self._proc
            self._proc = None
            reader = self._reader_thread
            self._reader_thread = None
            language = self._language
            prompt = self._prompt

        self._terminate_recorder(proc, reader)

        with self._lock:
            pcm_bytes = bytes(self._pcm)
            self._pcm = bytearray()
            cancelled = self._cancelled

        if cancelled:
            emit({"event": "cancelled"})
            return

        audio_ms = int(len(pcm_bytes) / (SAMPLE_RATE * SAMPLE_WIDTH) * 1000)
        if audio_ms < 200:
            emit({"event": "transcript", "text": "", "audioMs": audio_ms, "elapsedMs": 0})
            return

        emit({"event": "transcribing"})
        threading.Thread(
            target=self._transcribe_worker,
            args=(pcm_bytes, language, prompt, audio_ms),
            daemon=True,
        ).start()

    def cancel(self) -> None:
        with self._lock:
            self._cancelled = True
            was_active = self._active
            self._active = False
            proc = self._proc
            self._proc = None
            reader = self._reader_thread
            self._reader_thread = None
            self._pcm = bytearray()

        self._terminate_recorder(proc, reader)
        if was_active:
            emit({"event": "cancelled"})

    def _terminate_recorder(
        self,
        proc: Optional[subprocess.Popen],
        reader: Optional[threading.Thread],
    ) -> None:
        if proc is not None:
            try:
                proc.terminate()
                proc.wait(timeout=1.5)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass
        if reader is not None and reader.is_alive():
            reader.join(timeout=1.5)

    def _transcribe_worker(self, pcm_bytes: bytes, language: str, prompt: str, audio_ms: int) -> None:
        started = time.monotonic()
        tmp_path = None
        try:
            with tempfile.NamedTemporaryFile(prefix="termiable-voice-", suffix=".wav", delete=False) as tf:
                tmp_path = tf.name
            write_wav(tmp_path, pcm_bytes)
            text, device = self._transcriber.transcribe_wav(tmp_path, language, prompt)
            if self._cancelled:
                emit({"event": "cancelled"})
                return
            elapsed_ms = int((time.monotonic() - started) * 1000)
            emit({
                "event": "transcript",
                "text": text,
                "device": device,
                "audioMs": audio_ms,
                "elapsedMs": elapsed_ms,
            })
        except Exception as exc:
            emit({"event": "failed", "message": str(exc)})
        finally:
            if tmp_path and os.path.exists(tmp_path):
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass


def serve_loop() -> int:
    session = DictationSession()
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line or not line.startswith("{"):
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            continue
        op = msg.get("op")
        if op == "start":
            session.start(msg.get("language") or "fr", msg.get("prompt") or "")
        elif op == "stop":
            session.stop()
        elif op == "cancel":
            session.cancel()
    session.cancel()
    return 0


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[1] == "--probe":
        print(json.dumps(probe(), ensure_ascii=False))
        return 0
    if len(argv) >= 3 and argv[1] == "transcribe":
        wav_path = argv[2]
        transcriber = LocalTranscriber()
        text, device = transcriber.transcribe_wav(wav_path, language="fr")
        print(json.dumps({"text": text, "device": device}, ensure_ascii=False))
        return 0
    if len(argv) >= 2 and argv[1] == "serve":
        return serve_loop()
    print("Usage: linux_voice_daemon.py [--probe | serve | transcribe <wav>]", file=sys.stderr)
    return 64


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
