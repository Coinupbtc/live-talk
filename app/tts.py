"""Kokoro-82M voice on CPU (ONNX). ~0.6 s for a short sentence, ~0.9 s first call."""
from __future__ import annotations

import os
import threading
from pathlib import Path

import numpy as np
import soundfile as sf
from kokoro_onnx import Kokoro

HERE = os.environ.get("LIVE_TALK_MODELS_DIR") or str(Path(__file__).resolve().parent.parent / "models")
DEFAULT_VOICE = "am_michael"

# Kokoro voice ids are <language><gender>_<name>. Use the voice's own language, or a
# British voice is read with an American phoneme set and sounds wrong.
LANGS = {
    "af": "en-us", "am": "en-us", "bf": "en-gb", "bm": "en-gb",
    "ef": "es", "em": "es", "ff": "fr-fr", "hf": "hi", "hm": "hi",
    "if": "it", "im": "it", "jf": "ja", "jm": "ja",
    "pf": "pt-br", "pm": "pt-br", "zf": "zh", "zm": "zh",
}


def lang_for(voice: str) -> str:
    return LANGS.get((voice or "")[:2].lower(), "en-us")

_lock = threading.Lock()
_kokoro: Kokoro | None = None


def load() -> Kokoro:
    global _kokoro
    if _kokoro is not None:
        return _kokoro
    with _lock:
        if _kokoro is None:
            _kokoro = Kokoro(f"{HERE}/kokoro-v1.0.onnx", f"{HERE}/voices-v1.0.bin")
        return _kokoro


def voices() -> list[str]:
    k = load()
    return sorted(k.get_voices())


def wav_bytes(text: str, voice: str = DEFAULT_VOICE, speed: float = 1.0) -> tuple[bytes, float]:
    """Render text to a 24 kHz mono WAV. Returns (bytes, duration_seconds)."""
    k = load()
    with _lock:
        samples, sr = k.create(text, voice=voice or DEFAULT_VOICE, speed=speed,
                               lang=lang_for(voice or DEFAULT_VOICE))
    samples = np.asarray(samples, dtype=np.float32)
    # Kokoro is quiet; normalise to about -1 dBFS so phone speakers are clear.
    peak = float(np.max(np.abs(samples))) or 1.0
    samples = samples * (0.89 / peak)
    import io

    bio = io.BytesIO()
    sf.write(bio, samples, sr, format="WAV", subtype="PCM_16")
    return bio.getvalue(), len(samples) / sr
