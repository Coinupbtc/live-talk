"""Speech to text on CPU: faster-whisper large-v3-turbo int8, 2.1x realtime here."""
from __future__ import annotations

import threading
import time

import numpy as np

MODEL = "mobiuslabsgmbh/faster-whisper-large-v3-turbo"
TARGET_SR = 16000

_lock = threading.Lock()
_model = None


def load():
    global _model
    with _lock:
        if _model is None:
            from faster_whisper import WhisperModel

            _model = WhisperModel(MODEL, device="cpu", compute_type="int8", cpu_threads=16)
        return _model


def pcm16_to_float(pcm: bytes) -> np.ndarray:
    a = np.frombuffer(pcm, dtype=np.int16).astype(np.float32) / 32768.0
    return a


def transcribe_pcm16(pcm: bytes, sample_rate: int = 16000, prompt: str = "") -> tuple[str, float]:
    """Transcribe raw little-endian int16 mono audio. Returns (text, audio_seconds)."""
    audio = pcm16_to_float(pcm)
    dur = len(audio) / float(sample_rate)
    if dur < 0.25:
        return "", dur
    # Resample if the phone sent something other than 16 kHz.
    if sample_rate != TARGET_SR:
        n = int(len(audio) * TARGET_SR / sample_rate)
        audio = np.interp(
            np.linspace(0, len(audio) - 1, n, dtype=np.float32),
            np.arange(len(audio), dtype=np.float32),
            audio,
        ).astype(np.float32)
    # Optionally use a remote HTTP Whisper endpoint when LIVE_TALK_ASR_URL is explicitly configured.
    import json, os, urllib.request
    asr_url = os.environ.get("LIVE_TALK_ASR_URL", "")
    if asr_url:
        try:
            pcm16 = (np.clip(audio, -1.0, 1.0) * 32767.0).astype(np.int16).tobytes()
            req = urllib.request.Request(
                asr_url.rstrip("/") + "/transcribe",
                data=pcm16,
                headers={"Content-Type": "audio/pcm", "X-Language": "en", "X-Prompt": prompt or ""},
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=20) as resp:
                res = json.loads(resp.read().decode("utf-8"))
            return str(res.get("text", "")).strip(), dur
        except Exception:
            pass
    m = load()
    with _lock:
        segs, _info = m.transcribe(
            audio,
            beam_size=1,
            language="en",
            vad_filter=False,
            condition_on_previous_text=False,
            initial_prompt=prompt or None,
        )
        text = " ".join(s.text for s in segs).strip()
    return text, dur