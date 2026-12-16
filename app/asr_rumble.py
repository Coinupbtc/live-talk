"""Optional remote HTTP STT client with CPU Whisper as fallback.

Set LIVE_TALK_ASR_URL to the base URL of a compatible STT server
(e.g. http://127.0.0.1:8296) that exposes:

    GET  /health          -> {"ok": true, ...}
    POST /transcribe      -> {"text": "..."}   (WAV body, X-Language header)

When LIVE_TALK_ASR_URL is unset, this module reports itself unhealthy and
every call falls back to the local CPU engine. No hostnames, SSH commands,
or filesystem paths are hardcoded here.
"""
from __future__ import annotations

import io
import json
import os
import threading
import time
import urllib.error
import urllib.request
import wave

import numpy as np

ASR_URL = os.environ.get("LIVE_TALK_ASR_URL", "").rstrip("/")

_warming = threading.Lock()
_last_warm_try = 0.0


def _get(path: str, timeout: float = 0.6) -> bytes | None:
    if not ASR_URL:
        return None
    try:
        with urllib.request.urlopen(ASR_URL + path, timeout=timeout) as r:
            return r.read()
    except (urllib.error.URLError, OSError, TimeoutError):
        return None


def healthy() -> bool:
    if not ASR_URL:
        return False
    body = _get("/health")
    return bool(body and b'"ok": true' in body)


def touch() -> bool:
    """Count as activity so the server does not go idle mid-conversation."""
    if not ASR_URL:
        return False
    return _get("/health?touch=1") is not None


def start_warm() -> None:
    """No-op: the remote server manages its own lifecycle."""
    global _last_warm_try
    if not ASR_URL:
        return
    if not _warming.acquire(blocking=False):
        return
    try:
        if time.time() - _last_warm_try < 30:
            return
        _last_warm_try = time.time()
        _get("/health?touch=1", timeout=1.0)
    finally:
        _warming.release()


def _wav(pcm: bytes, sr: int) -> bytes:
    bio = io.BytesIO()
    with wave.open(bio, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(sr)
        w.writeframes(pcm)
    return bio.getvalue()


def transcribe_pcm16(pcm: bytes, sample_rate: int = 16000) -> tuple[str, float] | None:
    """Text via the remote model, or None if it is not available right now."""
    dur = len(pcm) / 2 / float(sample_rate)
    if dur < 0.25:
        return ("", dur)
    if not ASR_URL:
        return None
    if sample_rate != 16000:
        a = np.frombuffer(pcm, dtype=np.int16).astype(np.float32) / 32768.0
        n = int(len(a) * 16000 / sample_rate)
        a = np.interp(np.linspace(0, len(a) - 1, n, dtype=np.float32),
                      np.arange(len(a), dtype=np.float32), a)
        pcm = (np.clip(a, -1, 1) * 32767).astype("<i2").tobytes()
    body = _wav(pcm, 16000)
    try:
        req = urllib.request.Request(
            ASR_URL + "/transcribe", data=body,
            headers={"Content-Type": "application/octet-stream", "X-Language": "English"},
        )
        # Generous ceiling: a 20 s turn takes about 1.5 s on a GPU.
        with urllib.request.urlopen(req, timeout=12) as r:
            d = json.loads(r.read())
        text = (d.get("text") or "").strip()
        return (text, dur) if text else None
    except (urllib.error.URLError, OSError, TimeoutError, ValueError):
        start_warm()
        return None


def transcribe_partial_pcm16(pcm: bytes, sr: int = 16000, timeout: float = 2.5) -> tuple[str, float] | None:
    """Fast non-blocking partial transcription for live captions while the user is speaking."""
    if len(pcm) < 6400:
        return None
    if not healthy():
        return None
    if len(pcm) > 16000 * 2 * 10:
        pcm = pcm[-(16000 * 2 * 10):]
    if sr != 16000:
        a = np.frombuffer(pcm, dtype=np.int16).astype(np.float32) / 32768.0
        n = int(len(a) * 16000 / sr)
        a = np.interp(np.linspace(0, len(a) - 1, n, dtype=np.float32),
                      np.arange(len(a), dtype=np.float32), a)
        pcm = (np.clip(a, -1, 1) * 32767).astype("<i2").tobytes()
    body = _wav(pcm, 16000)
    try:
        req = urllib.request.Request(
            ASR_URL + "/transcribe", data=body,
            headers={"Content-Type": "application/octet-stream", "X-Language": "English"},
        )
        with urllib.request.urlopen(req, timeout=timeout) as r:
            d = json.loads(r.read())
        text = (d.get("text") or "").strip()
        return (text, len(pcm) / 2 / 16000.0) if text else None
    except (urllib.error.URLError, OSError, TimeoutError, ValueError):
        return None


def engine_status() -> dict:
    """Report which ASR engine is currently active."""
    if not ASR_URL:
        return {"active": "local-cpu", "remote_ok": False, "rumble_ok": False, "start9_ok": False}
    remote_ok = healthy()
    active = "remote-http" if remote_ok else "local-cpu"
    return {"active": active, "remote_ok": remote_ok, "rumble_ok": remote_ok, "start9_ok": False}