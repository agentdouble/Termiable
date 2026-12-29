#!/usr/bin/env python3
"""Unit tests for anti-loop VAD trimming, Whisper retry, and post-transcription cleanup."""

import importlib.util
import os
import tempfile
import unittest
from unittest import mock

import numpy as np

DAEMON_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "cto_voice_daemon.py")
spec = importlib.util.spec_from_file_location("cto_voice_daemon", DAEMON_PATH)
daemon = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(daemon)


class VoiceDaemonAntiLoopTests(unittest.TestCase):
    def test_collapse_tu_vois_50x(self) -> None:
        prefix = ", ".join(["Tu vois"] + ["tu vois"] * 49)
        raw = f"{prefix}, il faut corriger le bug."
        self.assertTrue(daemon.has_repetition_loop(raw))
        self.assertEqual(
            daemon.collapse_repetition_loops(raw),
            "Tu vois, il faut corriger le bug.",
        )

    def test_collapse_jeu1_regrate_15x(self) -> None:
        raw = "Jeu1 · regraté le " + " ".join(["jeu1 · regraté le"] * 14) + " jeu1"
        self.assertTrue(daemon.has_repetition_loop(raw))
        self.assertEqual(
            daemon.collapse_repetition_loops(raw),
            "Jeu1 · regraté le",
        )

    def test_preserves_natural_french(self) -> None:
        samples = [
            "Oui oui, c'est très très bien, nous nous sommes compris.",
            "Si si, vous vous êtes trompés sur ce point.",
            "Toc toc toc, qui est là ?",
            "Tu vois, tu vois ce que je veux dire ?",
            "Lance les tests sur Termiable puis pousse sur dev.",
        ]
        for sentence in samples:
            self.assertFalse(daemon.has_repetition_loop(sentence), sentence)
            self.assertEqual(daemon.collapse_repetition_loops(sentence), sentence)

    def test_clean_transcript_drops_silent_loops_and_duplicate_segments(self) -> None:
        segments = [
            {"text": "Tu vois, tu vois, tu vois, tu vois", "no_speech_prob": 0.91, "compression_ratio": 4.2},
            {"text": "Bonjour Jeremy.", "no_speech_prob": 0.05, "compression_ratio": 1.1},
            {"text": "Bonjour Jeremy.", "no_speech_prob": 0.05, "compression_ratio": 1.1},
            {"text": "Bonjour Jeremy.", "no_speech_prob": 0.05, "compression_ratio": 1.1},
            {"text": "On lance le build.", "no_speech_prob": 0.04, "compression_ratio": 1.2},
        ]
        self.assertEqual(
            daemon.clean_transcript(segments, ""),
            "Bonjour Jeremy. On lance le build.",
        )

    def test_trim_silence_strips_leading_trailing_and_collapses_long_pauses(self) -> None:
        # 5s audio at 16 kHz: 1s silence + 0.5s speech + 2s silence + 0.5s speech + 1s silence
        sr = 16_000
        audio = np.zeros(5 * sr, dtype=np.float32)
        audio[1 * sr : int(1.5 * sr)] = 0.5
        audio[int(3.5 * sr) : 4 * sr] = -0.5

        timestamps = [
            {"start": 1 * sr, "end": int(1.5 * sr)},
            {"start": int(3.5 * sr), "end": 4 * sr},
        ]
        trimmed = daemon.trim_silence_with_timestamps(audio, timestamps)
        self.assertIsNotNone(trimmed)
        assert trimmed is not None
        expected_len = int(0.5 * sr) + daemon.VAD_INTER_CHUNK_SILENCE_SAMPLES + int(0.5 * sr)
        self.assertEqual(trimmed.size, expected_len)
        self.assertTrue(np.allclose(trimmed[: int(0.5 * sr)], 0.5))
        self.assertTrue(np.allclose(trimmed[-int(0.5 * sr) :], -0.5))

        # Short pause <= 0.6s is merged without cutting original audio
        short_gap = [
            {"start": 1 * sr, "end": int(1.5 * sr)},
            {"start": int(1.8 * sr), "end": int(2.2 * sr)},
        ]
        merged = daemon.trim_silence_with_timestamps(audio, short_gap)
        self.assertIsNotNone(merged)
        assert merged is not None
        self.assertEqual(merged.size, int(1.2 * sr))

    def test_whisper_retries_without_initial_prompt_on_loop_signal(self) -> None:
        engine = daemon.WhisperTurboEngine()
        engine.available = True

        audio = np.full(16_000, 0.25, dtype=np.float32)
        calls: list[str] = []

        def fake_run(_audio, _lang, prompt):
            calls.append(prompt)
            if prompt:
                return {
                    "segments": [
                        {
                            "text": "Tu vois, tu vois, tu vois, tu vois, tu vois",
                            "compression_ratio": 5.5,
                            "no_speech_prob": 0.1,
                            "avg_logprob": -0.2,
                        }
                    ]
                }
            return {
                "segments": [
                    {
                        "text": "Corrige le bug sur Termiable.",
                        "compression_ratio": 1.2,
                        "no_speech_prob": 0.05,
                        "avg_logprob": -0.15,
                    }
                ]
            }

        with tempfile.NamedTemporaryFile(suffix=".wav") as tmp:
            import soundfile as sf

            sf.write(tmp.name, audio, 16_000)
            with mock.patch.object(engine, "_extract_speech_audio", return_value=audio), mock.patch.object(
                engine, "_run", side_effect=fake_run
            ):
                result = engine.transcribe(tmp.name, language="fr", initial_prompt="Vocabulaire technique : Termiable.")

        self.assertEqual(calls, ["Vocabulaire technique : Termiable.", ""])
        self.assertEqual(result, "Corrige le bug sur Termiable.")


if __name__ == "__main__":
    unittest.main()
