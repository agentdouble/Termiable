#!/usr/bin/env python3
"""Persistent local NDJSON voice daemon for Termiable CTO mode.

Provides three local on-device capabilities over stdin/stdout NDJSON:
1. Silero VAD (ONNX, 16 kHz mono Int16 PCM chunks -> speech probability)
2. Kokoro 82M TTS (kokoro-onnx, natural French & English voices -> WAV)
3. Whisper Turbo segment STT (mlx-whisper, mlx-community/whisper-large-v3-turbo)
"""

import base64
import json
import os
import sys
import tempfile
import traceback
import uuid

import numpy as np

MODELS_DIR = os.path.expanduser(
    os.environ.get("TERMISH_VOICE_MODELS", "~/.local/share/termish/voice-models/kokoro")
)
KOKORO_MODEL = os.path.join(MODELS_DIR, "kokoro-v1.0.onnx")
KOKORO_VOICES = os.path.join(MODELS_DIR, "voices-v1.0.bin")
WHISPER_REPO = os.environ.get(
    "TERMISH_WHISPER_MODEL", "mlx-community/whisper-large-v3-turbo"
)
TTS_TMP_DIR = os.path.join(tempfile.gettempdir(), "termish-cto-tts")
os.makedirs(TTS_TMP_DIR, exist_ok=True)


def emit(payload: dict) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


class SileroVADEngine:
    def __init__(self) -> None:
        self.available = False
        self.error = None
        self._model = None
        self._remainder = np.zeros(0, dtype=np.float32)
        try:
            import torch  # noqa: F401
        except Exception:
            pass
        try:
            from silero_vad import load_silero_vad

            self._model = load_silero_vad(onnx=True)
            self.available = True
        except Exception as exc:
            self.error = str(exc)

    def reset(self) -> None:
        self._remainder = np.zeros(0, dtype=np.float32)
        if self._model is not None and hasattr(self._model, "reset_states"):
            try:
                self._model.reset_states()
            except Exception:
                pass

    def process_pcm16(self, pcm_bytes: bytes, threshold: float = 0.45) -> dict:
        if not self.available or self._model is None:
            return {"available": False, "prob": 0.0, "speech": False}
        samples = np.frombuffer(pcm_bytes, dtype=np.int16).astype(np.float32) / 32768.0
        if self._remainder.size > 0:
            samples = np.concatenate([self._remainder, samples])

        frame_size = 512
        max_prob = 0.0
        offset = 0
        # silero_vad ONNX wrapper accepts torch.Tensor OR numpy depending on version
        while offset + frame_size <= samples.size:
            chunk = samples[offset : offset + frame_size]
            offset += frame_size
            prob = self._infer_frame(chunk)
            if prob > max_prob:
                max_prob = prob
        self._remainder = samples[offset:]
        return {
            "available": True,
            "prob": round(float(max_prob), 4),
            "speech": bool(max_prob >= threshold),
        }

    def _infer_frame(self, chunk: np.ndarray) -> float:
        try:
            import torch

            tensor = torch.from_numpy(chunk)
            val = self._model(tensor, 16000)
            return float(val.item() if hasattr(val, "item") else val)
        except Exception:
            val = self._model(chunk, 16000)
            return float(val.item() if hasattr(val, "item") else val)


class KokoroTTSEngine:
    def __init__(self) -> None:
        self.available = False
        self.error = None
        self._kokoro = None
        self.voices = []
        if not (os.path.isfile(KOKORO_MODEL) and os.path.isfile(KOKORO_VOICES)):
            self.error = "Modèles Kokoro 82M non téléchargés."
            return
        try:
            from kokoro_onnx import Kokoro

            self._kokoro = Kokoro(KOKORO_MODEL, KOKORO_VOICES)
            self.voices = sorted(list(self._kokoro.get_voices()))
            self.available = True
        except Exception as exc:
            self.error = str(exc)

    def curated_voices(self) -> list[str]:
        french = [v for v in self.voices if v.startswith(("ff_", "fm_"))]
        preferred_en = ["af_heart", "am_michael", "bf_emma", "bm_george"]
        english = [v for v in preferred_en if v in self.voices]
        if not english:
            english = [v for v in self.voices if v.startswith(("af_", "am_", "bf_", "bm_"))][:4]
        return french + english

    def synthesize(self, text: str, voice: str = "ff_siwis", lang: str = "fr-fr", speed: float = 1.05) -> tuple[str, float]:
        if not self.available or self._kokoro is None:
            raise RuntimeError(self.error or "Kokoro indisponible")
        import soundfile as sf

        requested_lang = (lang or "fr-fr").strip().lower()
        chosen_voice = voice if (not self.voices or voice in self.voices) else (
            "ff_siwis" if "ff_siwis" in self.voices else self.voices[0]
        )
        # Never let an English voice pronounce French text: when French is requested,
        # always use a native French Kokoro voice (ff_siwis) with the fr-fr phonemizer.
        if requested_lang.startswith("fr") and not chosen_voice.startswith(("ff_", "fm_")):
            if "ff_siwis" in self.voices:
                chosen_voice = "ff_siwis"

        effective_lang = requested_lang
        if chosen_voice.startswith(("ff_", "fm_")):
            effective_lang = "fr-fr"
        elif chosen_voice.startswith(("af_", "am_")):
            effective_lang = "en-us"
        elif chosen_voice.startswith(("bf_", "bm_")):
            effective_lang = "en-gb"

        samples, sample_rate = self._kokoro.create(
            text, voice=chosen_voice, speed=float(speed), lang=effective_lang
        )
        wav_path = os.path.join(TTS_TMP_DIR, f"{uuid.uuid4().hex}.wav")
        sf.write(wav_path, samples, sample_rate, subtype="PCM_16")
        duration = float(len(samples)) / float(sample_rate) if sample_rate > 0 else 0.0
        return wav_path, duration


class WhisperTurboEngine:
    def __init__(self) -> None:
        self.available = False
        self.error = None
        try:
            import mlx_whisper  # noqa: F401

            self.available = True
        except Exception as exc:
            self.error = str(exc)

    def transcribe(
        self, wav_path: str, language: str = "fr", initial_prompt: str = ""
    ) -> str:
        if not self.available:
            raise RuntimeError(self.error or "mlx-whisper indisponible")
        import mlx_whisper
        import soundfile as sf

        # Skip pure silence so Whisper does not hallucinate English filler or the initial_prompt.
        # Gently normalize quiet microphone captures so soft French speech transcribes cleanly.
        target_path = wav_path
        normalized_path = None
        try:
            audio, sr = sf.read(wav_path, dtype="float32")
            if audio.size == 0:
                return ""
            peak = float(np.max(np.abs(audio)))
            rms = float(np.sqrt(np.mean(audio * audio)))
            if peak < 0.002 or rms < 0.0004:
                return ""
            if peak < 0.35:
                gain = min(10.0, 0.7 / peak)
                audio = np.clip(audio * gain, -1.0, 1.0)
                normalized_path = wav_path + ".norm.wav"
                sf.write(normalized_path, audio, sr, subtype="PCM_16")
                target_path = normalized_path
        except Exception:
            pass

        lang_code = (language or "fr").strip().replace("_", "-").split("-")[0].lower()
        kwargs = {
            "path_or_hf_repo": WHISPER_REPO,
            "task": "transcribe",
            "temperature": 0.0,
            "condition_on_previous_text": False,
        }
        if lang_code:
            kwargs["language"] = lang_code
        cleaned_prompt = (initial_prompt or "").strip()
        if cleaned_prompt:
            kwargs["initial_prompt"] = cleaned_prompt
        try:
            result = mlx_whisper.transcribe(target_path, **kwargs)
            return (result.get("text") or "").strip()
        finally:
            if normalized_path and os.path.exists(normalized_path):
                try:
                    os.remove(normalized_path)
                except OSError:
                    pass


def main() -> int:
    vad = SileroVADEngine()
    tts = KokoroTTSEngine()
    whisper = WhisperTurboEngine()

    emit(
        {
            "event": "ready",
            "silero_vad": vad.available,
            "silero_error": vad.error,
            "kokoro": tts.available,
            "kokoro_error": tts.error,
            "kokoro_voices": tts.curated_voices(),
            "whisper_turbo": whisper.available,
            "whisper_error": whisper.error,
        }
    )

    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except Exception:
            continue
        op = msg.get("op")
        req_id = msg.get("id")

        if op == "shutdown":
            emit({"event": "bye"})
            return 0
        elif op == "status":
            emit(
                {
                    "event": "status",
                    "id": req_id,
                    "silero_vad": vad.available,
                    "kokoro": tts.available,
                    "whisper_turbo": whisper.available,
                }
            )
        elif op == "vad_reset":
            vad.reset()
        elif op == "vad":
            try:
                pcm = base64.b64decode(msg.get("pcm_b64") or "")
                threshold = float(msg.get("threshold", 0.45))
                res = vad.process_pcm16(pcm, threshold=threshold)
                res["event"] = "vad"
                if req_id:
                    res["id"] = req_id
                emit(res)
            except Exception as exc:
                emit({"event": "error", "id": req_id, "op": "vad", "error": str(exc)})
        elif op == "tts":
            try:
                text = (msg.get("text") or "").strip()
                if not text:
                    emit({"event": "tts_ready", "id": req_id, "wav_path": "", "duration": 0.0})
                    continue
                voice = msg.get("voice") or "ff_siwis"
                lang = msg.get("lang") or "fr-fr"
                speed = float(msg.get("speed", 1.05))
                wav_path, duration = tts.synthesize(text, voice=voice, lang=lang, speed=speed)
                emit(
                    {
                        "event": "tts_ready",
                        "id": req_id,
                        "wav_path": wav_path,
                        "duration": round(duration, 3),
                    }
                )
            except Exception as exc:
                emit(
                    {
                        "event": "tts_error",
                        "id": req_id,
                        "error": str(exc),
                        "trace": traceback.format_exc(limit=3),
                    }
                )
        elif op == "transcribe":
            try:
                wav_path = msg.get("wav_path") or ""
                language = msg.get("language") or "fr"
                initial_prompt = msg.get("initial_prompt") or ""
                text = whisper.transcribe(
                    wav_path, language=language, initial_prompt=initial_prompt
                )
                emit({"event": "transcript", "id": req_id, "text": text})
            except Exception as exc:
                emit({"event": "transcript_error", "id": req_id, "error": str(exc)})
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
