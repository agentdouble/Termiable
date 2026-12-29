#!/usr/bin/env python3
"""Persistent local NDJSON voice daemon for Termiable CTO mode.

Provides local on-device capabilities over stdin/stdout NDJSON:
1. Silero VAD (ONNX, 16 kHz mono Int16 PCM chunks -> speech probability)
2. Qwen3-TTS (mlx-audio, natural French voices) or Kokoro 82M -> streamed PCM16 chunks
3. Whisper Turbo segment STT (mlx-whisper, mlx-community/whisper-large-v3-turbo)

The main thread only reads commands and runs the VAD. Every model that uses the GPU lives on
one worker thread; dictation always goes first, even in the middle of a spoken sentence.
"""

import base64
import collections
import importlib.util
import json
import os
import re
import sys
import threading
import traceback
import unicodedata

import numpy as np

MODELS_DIR = os.path.expanduser(
    os.environ.get("TERMISH_VOICE_MODELS", "~/.local/share/termish/voice-models/kokoro")
)
KOKORO_MODEL = os.path.join(MODELS_DIR, "kokoro-v1.0.onnx")
KOKORO_VOICES = os.path.join(MODELS_DIR, "voices-v1.0.bin")
WHISPER_REPO = os.environ.get(
    "TERMISH_WHISPER_MODEL", "mlx-community/whisper-large-v3-turbo"
)
NATURAL_REPO = os.environ.get(
    "TERMISH_TTS_MODEL", "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit"
)
# Synthetic reference voices (made with Qwen3-TTS VoiceDesign, no real speaker involved).
NATURAL_VOICES_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "voices")
NATURAL_REFERENCE_TEXT = (
    "Bonjour, j'ai regardé le projet ce matin. Tout avance bien, il reste juste deux points "
    "à trancher ensemble avant de continuer."
)
STREAM_INTERVAL_SECONDS = 0.4

_emit_lock = threading.Lock()


def emit(payload: dict) -> None:
    line = json.dumps(payload, ensure_ascii=False) + "\n"
    with _emit_lock:
        sys.stdout.write(line)
        sys.stdout.flush()


def hf_model_cached(repo: str, filename: str) -> bool:
    try:
        from huggingface_hub import try_to_load_from_cache

        return isinstance(try_to_load_from_cache(repo, filename), str)
    except Exception:
        return False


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

    def stream(self, text: str, voice: str = "ff_siwis", lang: str = "fr-fr", speed: float = 1.0):
        if not self.available or self._kokoro is None:
            raise RuntimeError(self.error or "Kokoro indisponible")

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
        yield np.asarray(samples, dtype=np.float32), int(sample_rate)


class NaturalTTSEngine:
    """Qwen3-TTS speaking with one of the bundled synthetic French reference voices."""

    def __init__(self) -> None:
        self._model = None
        self.voices = []
        if os.path.isdir(NATURAL_VOICES_DIR):
            self.voices = sorted(
                name[:-4] for name in os.listdir(NATURAL_VOICES_DIR) if name.endswith(".wav")
            )
        self.available = bool(
            self.voices
            and importlib.util.find_spec("mlx_audio")
            and hf_model_cached(NATURAL_REPO, "model.safetensors")
        )
        self.error = None if self.available else "Voix naturelle non installée."

    def _load(self):
        if self._model is None:
            from mlx_audio.tts.utils import load_model

            self._model = load_model(NATURAL_REPO)
        return self._model

    def stream(self, text: str, voice: str, lang: str = "fr-fr", speed: float = 1.0):
        if not self.available:
            raise RuntimeError(self.error)
        model = self._load()
        chosen = voice if voice in self.voices else self.voices[0]
        # A runaway generation must not talk forever: 12.5 audio tokens per second of speech.
        max_tokens = int(12.5 * (4 + len(text) / 7))
        for result in model.generate(
            text=text,
            ref_audio=os.path.join(NATURAL_VOICES_DIR, f"{chosen}.wav"),
            ref_text=NATURAL_REFERENCE_TEXT,
            lang_code="french" if (lang or "fr").lower().startswith("fr") else "english",
            temperature=0.8,
            max_tokens=max_tokens,
            stream=True,
            streaming_interval=STREAM_INTERVAL_SECONDS,
        ):
            yield np.array(result.audio, dtype=np.float32).reshape(-1), int(model.sample_rate)


# Phrases Whisper learnt from subtitles and produces on silence or noise.
WHISPER_PHANTOMS = (
    "amara.org",
    "sous-titrage",
    "sous-titres réalisés",
    "sous-titres par",
    "merci d'avoir regardé",
    "abonnez-vous",
)


WORD_TOKEN_RE = re.compile(r"[^\W_]+(?:['’][^\W_]+)*", re.UNICODE)
MAX_REPETITION_NGRAM = 12
WHISPER_COMPRESSION_RATIO_THRESHOLD = 2.2
VAD_SPEECH_PAD_MS = 200
VAD_MIN_SILENCE_MS = 400
VAD_MERGE_GAP_SAMPLES = int(0.6 * 16_000)
VAD_INTER_CHUNK_SILENCE_SAMPLES = int(0.2 * 16_000)


def normalized_words(text: str) -> list[str]:
    folded = unicodedata.normalize("NFKC", text).lower()
    return re.findall(r"\w+", folded)


def _word_spans(text: str) -> list[tuple[str, int, int]]:
    spans: list[tuple[str, int, int]] = []
    for match in WORD_TOKEN_RE.finditer(text):
        token = unicodedata.normalize("NFKC", match.group(0)).lower().replace("’", "'")
        spans.append((token, match.start(), match.end()))
    return spans


def _find_repetition_loop(words: list[str], start: int) -> tuple[int, int] | None:
    """Returns (ngram_len, repeat_count) for the shortest pathological loop at `start`."""
    remaining = len(words) - start
    max_n = min(MAX_REPETITION_NGRAM, remaining // 3)
    if max_n < 1:
        return None
    for n in range(1, max_n + 1):
        threshold = 4 if n == 1 else 3
        if remaining < n * threshold:
            continue
        pattern = words[start : start + n]
        count = 1
        pos = start + n
        while pos + n <= len(words) and words[pos : pos + n] == pattern:
            count += 1
            pos += n
        if count >= threshold:
            return (n, count)
    return None


def _collapse_repetition_pass(text: str) -> tuple[str, bool]:
    spans = _word_spans(text)
    if len(spans) < 4:
        return text, False
    words = [s[0] for s in spans]
    out: list[str] = []
    cursor = 0
    i = 0
    changed = False

    while i < len(spans):
        loop = _find_repetition_loop(words, i)
        if loop is None:
            i += 1
            continue
        n, count = loop
        changed = True
        keep_end = spans[i + n - 1][2]
        out.append(text[cursor:keep_end])

        skip_end_idx = i + n * count
        # Also drop a trailing partial echo of the same n-gram immediately after the loop
        # (e.g. "Jeu1 · regraté le jeu1 · regraté le jeu1 · regraté le jeu1").
        if n >= 2:
            partial = 0
            while (
                partial < n - 1
                and skip_end_idx + partial < len(words)
                and words[skip_end_idx + partial] == words[i + partial]
            ):
                partial += 1
            skip_end_idx += partial

        last_skipped_end = spans[skip_end_idx - 1][2]
        cursor = last_skipped_end
        i = skip_end_idx

    if not changed:
        return text, False

    tail = text[cursor:]
    # Strip dangling separator left at the end of the string (e.g. "Tu vois, tu vois, tu vois," -> "Tu vois").
    if tail and not any(ch.isalnum() for ch in tail):
        cleaned_tail = tail.lstrip(" \t\r\n,·;:-–—")
        out.append(cleaned_tail)
    else:
        out.append(tail)

    result = "".join(out).strip()
    result = re.sub(r"[ \t]{2,}", " ", result)
    return result, True


def collapse_repetition_loops(text: str) -> str:
    """Collapses pathological ASR repetition loops (3+ repeats of an n-gram, 4+ of a single word)."""
    current = text.strip()
    if not current:
        return ""
    for _ in range(4):
        updated, changed = _collapse_repetition_pass(current)
        current = updated
        if not changed:
            break
    return current


def has_repetition_loop(text: str) -> bool:
    spans = _word_spans(text)
    if len(spans) < 4:
        return False
    words = [s[0] for s in spans]
    return any(_find_repetition_loop(words, i) is not None for i in range(len(words)))


def is_prompt_echo(text: str, prompt: str) -> bool:
    """Whisper sometimes recites its vocabulary prompt when it hears nothing usable."""
    words = normalized_words(text)
    reference = normalized_words(prompt)
    if len(words) < 4 or not reference:
        return False
    return f" {' '.join(words)} " in f" {' '.join(reference)} "


def clean_transcript(segments: list[dict], prompt: str) -> str:
    kept: list[str] = []
    last_norm: list[str] = []
    consecutive_same = 0
    for segment in segments:
        text = (segment.get("text") or "").strip()
        if not text:
            continue
        lowered = text.lower().replace("’", "'")
        if len(text) < 90 and any(phantom in lowered for phantom in WHISPER_PHANTOMS):
            continue
        no_speech = float(segment.get("no_speech_prob", 0) or 0)
        avg_logprob = float(segment.get("avg_logprob", 0) or 0)
        comp_ratio = float(segment.get("compression_ratio", 0) or 0)
        if no_speech > 0.8 and avg_logprob < -0.8:
            continue
        if no_speech > 0.85 and comp_ratio > WHISPER_COMPRESSION_RATIO_THRESHOLD:
            continue
        if is_prompt_echo(text, prompt):
            continue
        cleaned_seg = collapse_repetition_loops(text)
        if not cleaned_seg:
            continue
        seg_norm = normalized_words(cleaned_seg)
        if seg_norm and seg_norm == last_norm:
            consecutive_same += 1
            if consecutive_same >= 2:
                continue
        else:
            last_norm = seg_norm
            consecutive_same = 1
        kept.append(cleaned_seg)
    joined = collapse_repetition_loops(" ".join(kept).strip())
    return "" if is_prompt_echo(joined, prompt) else joined


def trim_silence_with_timestamps(
    audio: np.ndarray,
    timestamps: list[dict],
    merge_gap_samples: int = VAD_MERGE_GAP_SAMPLES,
    inter_chunk_silence_samples: int = VAD_INTER_CHUNK_SILENCE_SAMPLES,
) -> np.ndarray | None:
    """Keeps only VAD-detected speech intervals, merging short pauses and collapsing long silences."""
    if audio.size == 0 or not timestamps:
        return None
    n = int(audio.size)
    merged: list[tuple[int, int]] = []
    for item in timestamps:
        start = max(0, min(n, int(item["start"])))
        end = max(start, min(n, int(item["end"])))
        if end <= start:
            continue
        if merged and start <= merged[-1][1] + merge_gap_samples:
            merged[-1] = (merged[-1][0], max(merged[-1][1], end))
        else:
            merged.append((start, end))
    if not merged:
        return None
    if len(merged) == 1:
        start, end = merged[0]
        return np.ascontiguousarray(audio[start:end], dtype=np.float32)
    gap = np.zeros(inter_chunk_silence_samples, dtype=np.float32)
    pieces: list[np.ndarray] = []
    for idx, (start, end) in enumerate(merged):
        if idx > 0:
            pieces.append(gap)
        pieces.append(audio[start:end])
    return np.ascontiguousarray(np.concatenate(pieces), dtype=np.float32)


class WhisperTurboEngine:
    def __init__(self) -> None:
        self.available = False
        self.error = None
        self._vad = None
        try:
            import mlx_whisper  # noqa: F401

            self.available = True
        except Exception as exc:
            self.error = str(exc)

    def warm(self) -> None:
        if self.available:
            self._run(np.zeros(16_000, dtype=np.float32), "fr", "")

    def _extract_speech_audio(self, audio: np.ndarray) -> np.ndarray | None:
        try:
            from silero_vad import get_speech_timestamps, load_silero_vad

            if self._vad is None:
                self._vad = load_silero_vad(onnx=True)
            import torch

            timestamps = get_speech_timestamps(
                torch.from_numpy(audio),
                self._vad,
                threshold=0.3,
                min_speech_duration_ms=90,
                min_silence_duration_ms=VAD_MIN_SILENCE_MS,
                speech_pad_ms=VAD_SPEECH_PAD_MS,
                sampling_rate=16_000,
            )
            return trim_silence_with_timestamps(audio, timestamps)
        except Exception:
            return audio

    def _run(self, audio: np.ndarray, language: str, prompt: str) -> dict:
        import mlx_whisper

        kwargs = {
            "path_or_hf_repo": WHISPER_REPO,
            "task": "transcribe",
            "temperature": (0.0, 0.2, 0.4, 0.6, 0.8),
            "compression_ratio_threshold": WHISPER_COMPRESSION_RATIO_THRESHOLD,
            "logprob_threshold": -1.0,
            "no_speech_threshold": 0.6,
            "condition_on_previous_text": False,
            "language": language,
        }
        if prompt:
            kwargs["initial_prompt"] = prompt
        return mlx_whisper.transcribe(audio, **kwargs)

    @staticmethod
    def _segments_have_loop_signal(segments: list[dict]) -> bool:
        for seg in segments:
            if float(seg.get("compression_ratio", 0) or 0) > WHISPER_COMPRESSION_RATIO_THRESHOLD:
                return True
            if has_repetition_loop((seg.get("text") or "").strip()):
                return True
        return False

    def transcribe(self, wav_path: str, language: str = "fr", initial_prompt: str = "") -> str:
        if not self.available:
            raise RuntimeError(self.error or "mlx-whisper indisponible")
        import soundfile as sf

        audio, sample_rate = sf.read(wav_path, dtype="float32")
        if audio.ndim > 1:
            audio = audio.mean(axis=1)
        if audio.size == 0:
            return ""
        if sample_rate != 16_000:
            from scipy.signal import resample_poly

            audio = resample_poly(audio, 16_000, sample_rate).astype(np.float32)
        peak = float(np.max(np.abs(audio)))
        if peak < 0.002:
            return ""
        if peak < 0.35:
            audio = np.clip(audio * min(10.0, 0.7 / peak), -1.0, 1.0)
        speech_audio = self._extract_speech_audio(audio)
        if speech_audio is None or speech_audio.size == 0:
            return ""

        lang_code = (language or "fr").strip().replace("_", "-").split("-")[0].lower()
        prompt = (initial_prompt or "").strip()
        result = self._run(speech_audio, lang_code, prompt)
        segments = result.get("segments") or []

        # If initial_prompt triggered a high-compression / repetition loop on the first window,
        # retry once without initial_prompt and keep the cleaner output.
        if prompt and self._segments_have_loop_signal(segments):
            retry_result = self._run(speech_audio, lang_code, "")
            retry_segments = retry_result.get("segments") or []
            if retry_segments and not self._segments_have_loop_signal(retry_segments):
                return clean_transcript(retry_segments, "")
            retry_clean = clean_transcript(retry_segments, "")
            orig_clean = clean_transcript(segments, prompt)
            return retry_clean if retry_clean and len(retry_clean) >= len(orig_clean) else orig_clean

        return clean_transcript(segments, prompt)


class ModelWorker(threading.Thread):
    """Owns the GPU models. Dictation is served before speech, between two audio chunks."""

    def __init__(self, whisper: WhisperTurboEngine, engines: dict) -> None:
        super().__init__(daemon=True)
        self.whisper = whisper
        self.engines = engines
        self._condition = threading.Condition()
        self._dictations = collections.deque()
        self._speech = collections.deque()
        self._speech_epoch = 0

    def submit_dictation(self, job: dict) -> None:
        with self._condition:
            self._dictations.append(job)
            self._condition.notify()

    def submit_speech(self, job: dict) -> None:
        with self._condition:
            self._speech.append((self._speech_epoch, job))
            self._condition.notify()

    def cancel_speech(self) -> None:
        with self._condition:
            self._speech_epoch += 1
            self._speech.clear()

    def run(self) -> None:
        while True:
            with self._condition:
                while not self._dictations and not self._speech:
                    self._condition.wait()
                epoch, job = (0, None) if self._dictations else self._speech.popleft()
            if job is None:
                self._drain_dictations()
            elif job.get("op") == "warm":
                self._warm(job)
            else:
                self._speak(epoch, job)

    def _drain_dictations(self) -> None:
        while True:
            with self._condition:
                if not self._dictations:
                    return
                job = self._dictations.popleft()
            try:
                text = self.whisper.transcribe(
                    job.get("wav_path") or "",
                    language=job.get("language") or "fr",
                    initial_prompt=job.get("initial_prompt") or "",
                )
                emit({"event": "transcript", "id": job.get("id"), "text": text})
            except Exception as exc:
                emit({"event": "transcript_error", "id": job.get("id"), "error": str(exc)})

    def _warm(self, job: dict) -> None:
        """Loads the models ahead of time so the first exchange is as fast as the next ones."""
        try:
            self.whisper.warm()
            self._drain_dictations()
            engine = self.engines.get(job.get("engine"))
            if engine is not None and engine.available:
                for _ in engine.stream("Bonjour, je suis prêt.", voice=job.get("voice") or ""):
                    self._drain_dictations()
        except Exception as exc:
            emit({"event": "error", "op": "warm", "error": str(exc)})

    def _speak(self, epoch: int, job: dict) -> None:
        req_id = job.get("id")
        try:
            text = (job.get("text") or "").strip()
            engine = self.engines.get(job.get("engine") or "kokoro")
            if engine is None:
                raise RuntimeError("Moteur de synthèse inconnu.")
            if text:
                for samples, rate in engine.stream(
                    text,
                    voice=job.get("voice") or "",
                    lang=job.get("lang") or "fr-fr",
                    speed=float(job.get("speed", 1.0)),
                ):
                    if epoch != self._speech_epoch:
                        return
                    pcm = (np.clip(samples, -1.0, 1.0) * 32767.0).astype("<i2")
                    emit(
                        {
                            "event": "tts_chunk",
                            "id": req_id,
                            "sample_rate": rate,
                            "pcm_b64": base64.b64encode(pcm.tobytes()).decode("ascii"),
                        }
                    )
                    self._drain_dictations()
            emit({"event": "tts_done", "id": req_id})
        except Exception as exc:
            emit(
                {
                    "event": "tts_error",
                    "id": req_id,
                    "error": str(exc),
                    "trace": traceback.format_exc(limit=3),
                }
            )


def main() -> int:
    vad = SileroVADEngine()
    kokoro = KokoroTTSEngine()
    natural = NaturalTTSEngine()
    whisper = WhisperTurboEngine()
    worker = ModelWorker(whisper, {"kokoro": kokoro, "natural": natural})
    worker.start()

    emit(
        {
            "event": "ready",
            "silero_vad": vad.available,
            "silero_error": vad.error,
            "kokoro": kokoro.available,
            "kokoro_error": kokoro.error,
            "kokoro_voices": kokoro.curated_voices(),
            "natural_voice": natural.available,
            "natural_voice_error": natural.error,
            "natural_voices": natural.voices,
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

        if op == "shutdown":
            emit({"event": "bye"})
            return 0
        elif op == "vad_reset":
            vad.reset()
        elif op == "vad":
            try:
                pcm = base64.b64decode(msg.get("pcm_b64") or "")
                res = vad.process_pcm16(pcm, threshold=float(msg.get("threshold", 0.45)))
                res["event"] = "vad"
                emit(res)
            except Exception as exc:
                emit({"event": "error", "op": "vad", "error": str(exc)})
        elif op in ("tts", "warm"):
            worker.submit_speech(msg)
        elif op == "tts_cancel":
            worker.cancel_speech()
        elif op == "transcribe":
            worker.submit_dictation(msg)
    return 0


if __name__ == "__main__":
    # Skip interpreter teardown: a model may still be running on the worker thread.
    code = main()
    sys.stdout.flush()
    os._exit(code)
