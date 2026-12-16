"""Fast acoustic prosody feature extraction for Live Talk v2.

Pure stdlib + numpy. No GPU, no model weights, <15 ms per turn on typical
2-6 second utterances. Designed to run alongside Rumble STT on raw PCM16
16 kHz audio captured by the browser (or WAV bytes, or WebM/Opus via ffmpeg).
"""

from __future__ import annotations

import io
import json
import math
import shutil
import struct
import subprocess
import sys
import time
import wave

import numpy as np

_FRAME_MS = 20.0
_F0_MIN = 75.0
_F0_MAX = 380.0
_SILENCE_DBFS = -60.0


def _pcm16_to_float(pcm: bytes) -> np.ndarray:
    if not pcm:
        return np.zeros(0, dtype=np.float32)
    n = len(pcm) // 2
    if n == 0:
        return np.zeros(0, dtype=np.float32)
    arr = np.frombuffer(pcm[: n * 2], dtype="<i2").astype(np.float32)
    return arr / 32768.0


def _strip_wav(data: bytes) -> bytes | None:
    """Return raw PCM payload if `data` is a RIFF/WAVE container, else None."""
    if len(data) < 44 or data[:4] != b"RIFF" or data[8:12] != b"WAVE":
        return None
    try:
        with wave.open(io.BytesIO(data), "rb") as w:
            if w.getsampwidth() != 2:
                return None
            return w.readframes(w.getnframes())
    except Exception:
        return None


def _ffmpeg_decode(data: bytes, sr: int) -> bytes:
    """Best-effort decode of WebM/Opus/etc. to PCM16 mono via ffmpeg (2s cap)."""
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        return b""
    try:
        proc = subprocess.run(
            [
                ffmpeg, "-hide_banner", "-loglevel", "error",
                "-i", "pipe:0", "-f", "s16le", "-ac", "1", "-ar", str(sr),
                "pipe:1",
            ],
            input=data,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=2.0,
            check=False,
        )
        return proc.stdout or b""
    except Exception:
        return b""


def _dbfs(x: float) -> float:
    if x <= 1e-9:
        return _SILENCE_DBFS
    return max(_SILENCE_DBFS, 20.0 * math.log10(x))


def _estimate_f0(samples: np.ndarray, sr: int) -> float:
    """Autocorrelation pitch estimate in the 75-380 Hz human speech band."""
    if samples.size < int(sr * 0.05):
        return 0.0
    x = samples - float(np.mean(samples))
    energy = float(np.dot(x, x))
    if energy < 1e-6:
        return 0.0
    # Downsample to ~8 kHz for speed; still plenty for 380 Hz.
    step = max(1, sr // 8000)
    if step > 1:
        x = x[::step]
        sr_eff = sr / step
    else:
        sr_eff = float(sr)
    max_lag = min(int(sr_eff / _F0_MIN), x.size - 1)
    min_lag = max(1, int(sr_eff / _F0_MAX))
    if max_lag <= min_lag:
        return 0.0
    # FFT-based autocorrelation.
    n = 1 << int(math.ceil(math.log2(2 * x.size)))
    spec = np.fft.rfft(x, n)
    ac = np.fft.irfft(spec * np.conj(spec), n)[: max_lag + 1]
    if ac[0] <= 0:
        return 0.0
    ac = ac / ac[0]
    seg = ac[min_lag:max_lag + 1]
    if seg.size == 0:
        return 0.0
    idx = int(np.argmax(seg))
    peak = float(seg[idx])
    if peak < 0.25:
        return 0.0
    lag = min_lag + idx
    # Parabolic refinement.
    if 0 < lag < ac.size - 1:
        y0, y1, y2 = ac[lag - 1], ac[lag], ac[lag + 1]
        denom = (y0 - 2 * y1 + y2)
        if abs(denom) > 1e-9:
            lag = lag + 0.5 * (y0 - y2) / denom
    if lag <= 0:
        return 0.0
    f0 = sr_eff / lag
    if f0 < _F0_MIN or f0 > _F0_MAX:
        return 0.0
    return float(f0)


def _frame_energies(samples: np.ndarray, sr: int) -> np.ndarray:
    frame_len = max(1, int(sr * _FRAME_MS / 1000.0))
    if samples.size < frame_len:
        return np.array([float(np.sqrt(np.mean(samples ** 2)))], dtype=np.float32)
    n_frames = samples.size // frame_len
    trimmed = samples[: n_frames * frame_len].reshape(n_frames, frame_len)
    return np.sqrt(np.mean(trimmed ** 2, axis=1)).astype(np.float32)


def _syllable_rate(env: np.ndarray, sr: int) -> float:
    """Approximate syllable-onset rate (onsets/sec) from the energy envelope."""
    if env.size < 4:
        return 0.0
    frame_s = _FRAME_MS / 1000.0
    # Smooth envelope lightly.
    kernel = np.array([0.25, 0.5, 0.25], dtype=np.float32)
    smooth = np.convolve(env, kernel, mode="same")
    floor = float(np.percentile(smooth, 20))
    peak = float(np.percentile(smooth, 95))
    if peak <= floor + 1e-6:
        return 0.0
    thresh = floor + 0.35 * (peak - floor)
    above = smooth > thresh
    onsets = int(np.sum(above[1:] & ~above[:-1]))
    dur = env.size * frame_s
    if dur <= 0:
        return 0.0
    return onsets / dur


def _pace_label(rate: float) -> str:
    if rate >= 5.5:
        return "fast"
    if rate <= 2.2:
        return "slow"
    return "normal"


def _tone_tag(rms_dbfs: float, speech_ratio: float, pace: str, f0: float) -> str:
    if rms_dbfs < -38.0 or speech_ratio < 0.25:
        return "quiet/hesitant"
    if rms_dbfs > -14.0 and pace == "fast":
        return "energized/fast"
    if rms_dbfs > -14.0:
        return "emphatic/loud"
    if pace == "fast":
        return "energized/fast"
    if pace == "slow" and speech_ratio < 0.6:
        return "quiet/hesitant"
    if f0 > 0 and f0 >= 190.0 and rms_dbfs > -24.0:
        return "energized/fast"
    if pace == "slow":
        return "calm/steady"
    return "neutral"


def analyze_pcm16(pcm: bytes, sr: int = 16000) -> dict:
    """Extract prosody features from raw PCM16 mono audio. Never raises."""
    t0 = time.perf_counter()
    try:
        samples = _pcm16_to_float(pcm)
        if samples.size == 0:
            return _empty_result(t0)
        duration_s = samples.size / float(sr)
        rms = float(np.sqrt(np.mean(samples ** 2)))
        peak = float(np.max(np.abs(samples)))
        rms_dbfs = _dbfs(rms)
        peak_dbfs = _dbfs(peak)

        env = _frame_energies(samples, sr)
        if env.size == 0:
            speech_ratio = 0.0
        else:
            noise_floor = float(np.percentile(env, 15))
            adaptive = max(noise_floor * 2.5, 10 ** (-45.0 / 20.0))
            speech_ratio = float(np.mean(env > adaptive))

        f0 = _estimate_f0(samples, sr)
        rate = _syllable_rate(env, sr)
        pace = _pace_label(rate)
        tone = _tone_tag(rms_dbfs, speech_ratio, pace, f0)

        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        prompt_tag = (
            f"[prosody: {tone}, {rms_dbfs:.0f}dB, "
            f"{f0:.0f}Hz, {duration_s:.1f}s]"
        )
        return {
            "duration_s": round(duration_s, 3),
            "rms_dbfs": round(rms_dbfs, 2),
            "peak_dbfs": round(peak_dbfs, 2),
            "speech_ratio": round(speech_ratio, 3),
            "f0_hz": round(f0, 1),
            "pace_label": pace,
            "tone_tag": tone,
            "elapsed_ms": round(elapsed_ms, 2),
            "prompt_tag": prompt_tag,
        }
    except Exception:
        return _empty_result(t0)


def _empty_result(t0: float) -> dict:
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    return {
        "duration_s": 0.0,
        "rms_dbfs": _SILENCE_DBFS,
        "peak_dbfs": _SILENCE_DBFS,
        "speech_ratio": 0.0,
        "f0_hz": 0.0,
        "pace_label": "normal",
        "tone_tag": "neutral",
        "elapsed_ms": round(elapsed_ms, 2),
        "prompt_tag": "[prosody: neutral, -60dB, 0Hz, 0.0s]",
    }


def analyze_audio_bytes(data: bytes, sr: int = 16000) -> dict:
    """Analyze raw PCM16, WAV, or (via ffmpeg) WebM/Opus bytes. Never raises."""
    try:
        if not data:
            return analyze_pcm16(b"", sr)
        pcm = _strip_wav(data)
        if pcm is None:
            # Heuristic: raw PCM16 has no RIFF header; try ffmpeg only if it
            # looks like a container (EBML/WebM/Ogg/MP4 magic).
            magic = data[:4]
            if magic in (b"\x1a\x45\xdf\xa3", b"OggS") or data[4:8] == b"ftyp":
                pcm = _ffmpeg_decode(data, sr)
            else:
                pcm = data
        return analyze_pcm16(pcm, sr)
    except Exception:
        return analyze_pcm16(b"", sr)


def _synth(freq: float, amp: float, dur_s: float, sr: int = 16000) -> bytes:
    n = int(sr * dur_s)
    t = np.arange(n, dtype=np.float32) / sr
    # Simple voiced-like signal: fundamental + 2 harmonics with syllable envelope.
    sig = (
        0.6 * np.sin(2 * np.pi * freq * t)
        + 0.25 * np.sin(2 * np.pi * 2 * freq * t)
        + 0.15 * np.sin(2 * np.pi * 3 * freq * t)
    )
    # Syllable gating at ~4 Hz.
    gate = 0.5 + 0.5 * np.sin(2 * np.pi * 4.0 * t)
    sig = sig * gate * amp
    sig = np.clip(sig, -1.0, 1.0)
    return (sig * 32767.0).astype("<i2").tobytes()


def _self_test() -> int:
    sr = 16000
    calm = _synth(120.0, 0.15, 3.0, sr)
    energized = _synth(220.0, 0.85, 3.0, sr)
    r_calm = analyze_pcm16(calm, sr)
    r_energized = analyze_pcm16(energized, sr)
    ok = (
        r_calm["elapsed_ms"] < 50.0
        and r_energized["elapsed_ms"] < 50.0
        and r_calm["f0_hz"] > 0
        and r_energized["f0_hz"] > 0
        and r_energized["rms_dbfs"] > r_calm["rms_dbfs"]
    )
    out = {
        "ok": ok,
        "calm": r_calm,
        "energized": r_energized,
    }
    print(json.dumps(out, indent=2))
    return 0 if ok else 1


if __name__ == "__main__":
    if "--self-test" in sys.argv:
        sys.exit(_self_test())
    print("usage: python -m app.prosody --self-test", file=sys.stderr)
    sys.exit(2)