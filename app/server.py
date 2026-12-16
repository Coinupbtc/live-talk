"""Live Talk — hands-free local voice companion for OpenAI-compatible LLMs.

    /                 the phone app
    /health           liveness + warm model state
    /api/stt          POST raw PCM16 mono 16k  -> {"text": ...}
    /api/chat         POST {"text": ...}       -> streams NDJSON lines
                          {"t":"sentence","s":...}  speak this now
                          {"t":"full","s":...}      turn finished
    /api/tts          POST {"text":..., "voice":...} -> audio/wav
    /api/voices       list of Kokoro voices
    /api/transcript   today's saved turns
"""
from __future__ import annotations

import json
import os
import sys
from contextlib import asynccontextmanager
import time
from datetime import datetime
from pathlib import Path

_APP_DIR = str(Path(__file__).resolve().parent)
if _APP_DIR not in sys.path:
    sys.path.insert(0, _APP_DIR)

from fastapi import FastAPI, Request
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import FileResponse, JSONResponse, Response, StreamingResponse
from fastapi.staticfiles import StaticFiles

import asr
import asr_rumble
import cast as castmod
import persona
import tts
import facts
import store
import watch
import ws_live
from llm import Brain

HERE = Path(str(Path(__file__).resolve().parent.parent) + "")
DATA = HERE / "data"
DATA.mkdir(exist_ok=True)
STATIC = HERE / "app" / "static"

_brains: dict[str, Brain] = {}
_active = {"char": castmod.DEFAULT.id}


def brain_for(char_id: str) -> Brain:
    c = castmod.get(char_id)
    if c.id not in _brains:
        _brains[c.id] = Brain(castmod.prompt(c.id), facts=facts.facts, char_id=c.id, store=store.get_store())
    return _brains[c.id]


brain = brain_for(castmod.DEFAULT.id)
started = time.time()


def _log_path() -> Path:
    return DATA / f"transcript-{datetime.now():%Y-%m-%d}.jsonl"


def _append(kind: str, text: str, meta: dict | None = None) -> None:
    rec = {"ts": datetime.now().isoformat(timespec="seconds"), "who": kind, "text": text}
    if meta:
        rec.update(meta)
    with _log_path().open("a") as f:
        f.write(json.dumps(rec, ensure_ascii=False) + "\n")


@asynccontextmanager
async def lifespan(_app):
    """Load the voice and the ears before the first phone tap (about 3 s total)."""
    import threading

    def _load():
        try:
            n = len(tts.voices())
            # CPU faster-whisper (~2 GB) loads lazily in asr.transcribe_pcm16 only if Rumble GPU is unavailable
            if not asr_rumble.healthy():
                asr_rumble.start_warm()
            print(f"[warm] tts voices={n} asr=lazy-fallback", flush=True)
        except Exception as exc:  # never block serving on a warm-up failure
            print(f"[warm] FAILED {type(exc).__name__}: {exc}", flush=True)

    threading.Thread(target=_load, daemon=True).start()
    yield


app = FastAPI(title="Live Talk", lifespan=lifespan)


@app.middleware("http")
async def access_log(request: Request, call_next):
    """One line per request: proves what the phone actually sent, and from where."""
    t0 = time.time()
    response = await call_next(request)
    ms = int((time.time() - t0) * 1000)
    host = request.headers.get("x-forwarded-for") or (request.client.host if request.client else "?")
    print(f"[req] {request.method} {request.url.path} {response.status_code} {ms}ms from {host}", flush=True)
    return response


@app.get("/health")
def health():
    br = brain_for(_active["char"])
    return {
        "ok": True,
        "uptime_s": round(time.time() - started, 1),
        "turns": len([m for m in br.history if m["role"] == "user"]),
        "character": _active["char"],
        "voices": len(tts.voices()) if tts._kokoro else None,
        "brain": brain.model,
        "v2": True,
        "ws_clients": ws_live.ws_client_count(),
    }


@app.post("/api/stt")
async def stt(request: Request):
    pcm = await request.body()
    if not pcm:
        return JSONResponse({"error": "empty audio"}, status_code=400)
    if len(pcm) > 5_000_000:
        return JSONResponse({"error": "audio too large"}, status_code=413)
    if len(pcm) % 2:
        pcm = pcm[:-1]
    t0 = time.time()
    # GPU ears first (Rumble on a free Spark); CPU Whisper is the fallback.
    got = await run_in_threadpool(asr_rumble.transcribe_pcm16, pcm, 16000)
    engine = "rumble"
    if got is None:
        text, dur = await run_in_threadpool(asr.transcribe_pcm16, pcm, 16000)
        engine = "whisper"
    else:
        text, dur = got
    ms = int((time.time() - t0) * 1000)
    if text:
        _append("user", text, {"audio_s": round(dur, 2), "stt_ms": ms, "stt_engine": engine})
    return {"text": text, "audio_s": round(dur, 2), "stt_ms": ms, "engine": engine}


async def _json_dict(request: Request) -> dict | None:
    try:
        body = await request.json()
        return body if isinstance(body, dict) else None
    except Exception:
        return None


@app.post("/api/chat")
async def chat(request: Request):
    body = await _json_dict(request)
    if body is None:
        return JSONResponse({"error": "invalid json"}, status_code=400)
    raw_text = body.get("text")
    text = raw_text.strip() if isinstance(raw_text, str) else ""
    if not text:
        return JSONResponse({"error": "no text"}, status_code=400)
    if len(text) > 8000:
        return JSONResponse({"error": "text too long"}, status_code=413)
    char_id = str(body.get("char") or _active["char"]).lower()
    _active["char"] = castmod.get(char_id).id
    br = brain_for(_active["char"])
    if body.get("reset"):
        br.reset()

    def gen():
        t0 = time.time()
        first = None
        full = ""
        try:
            for kind, s in br.stream(text):
                if kind == "sentence":
                    if first is None:
                        first = time.time() - t0
                    yield json.dumps({"t": "sentence", "s": s}) + "\n"
                else:
                    full = s
            _append("agent", full, {"llm_first_s": round(first or 0, 2)})
            yield json.dumps({"t": "full", "s": full, "first_s": round(first or 0, 2)}) + "\n"
        except Exception as exc:  # brain down, timeout, bad JSON
            yield json.dumps({"t": "error", "s": f"{type(exc).__name__}: {exc}"}) + "\n"

    return StreamingResponse(gen(), media_type="application/x-ndjson")


@app.post("/api/tts")
async def say(request: Request):
    body = await _json_dict(request)
    if body is None:
        return JSONResponse({"error": "invalid json"}, status_code=400)
    raw_text = body.get("text")
    text = raw_text.strip() if isinstance(raw_text, str) else ""
    if not text:
        return JSONResponse({"error": "no text"}, status_code=400)
    if len(text) > 2000:
        text = text[:2000]
    voice = body.get("voice") or tts.DEFAULT_VOICE
    if voice not in tts.voices():
        voice = tts.DEFAULT_VOICE
    try:
        speed = max(0.7, min(1.4, float(body.get("speed") or 1.0)))
    except (TypeError, ValueError):
        speed = 1.0
    t0 = time.time()
    data, dur = await run_in_threadpool(tts.wav_bytes, text, voice, speed)
    print(f"[tts] {len(text)} chars -> {dur:.2f}s audio in {time.time()-t0:.2f}s", flush=True)
    return Response(content=data, media_type="audio/wav", headers={"X-Audio-Seconds": f"{dur:.2f}"})


@app.post("/api/warm")
def warm_ears():
    """Called by the phone while a session is open: keep the GPU ears loaded."""
    if asr_rumble.healthy():
        asr_rumble.touch()
        return {"ok": True, "warm": True}
    asr_rumble.start_warm()
    return {"ok": True, "warm": False}


@app.get("/api/cast")
def cast_list():
    return {"cast": castmod.listing(), "active": _active["char"]}


@app.post("/api/cast")
async def cast_switch(request: Request):
    body = await _json_dict(request)
    if body is None:
        return JSONResponse({"error": "invalid json"}, status_code=400)
    c = castmod.get(str(body.get("id") or "").lower())
    _active["char"] = c.id
    return {"ok": True, "character": {"id": c.id, "name": c.name, "voice": c.voice, "tag": c.tag},
            "turns": len(brain_for(c.id).history)}


@app.get("/api/voices")
def voices():
    return {"voices": tts.voices(), "default": tts.DEFAULT_VOICE}


@app.get("/api/transcript")
def transcript(day: str | None = None):
    import re
    if day is not None:
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", day):
            return JSONResponse({"error": "invalid day (expected YYYY-MM-DD)"}, status_code=400)
        day_str = day
    else:
        day_str = f"{datetime.now():%Y-%m-%d}"
    p = DATA / f"transcript-{day_str}.jsonl"
    if not p.exists():
        return {"turns": []}
    turns = [json.loads(line) for line in p.read_text().splitlines() if line.strip()]
    return {"turns": turns}


@app.post("/api/reset")
async def reset(request: Request):
    char_id = None
    try:
        raw = await request.body()
        if raw:
            body = json.loads(raw)
            if isinstance(body, dict) and body.get("char"):
                char_id = castmod.get(str(body["char"]).lower()).id
    except Exception:
        pass
    if char_id:
        if char_id in _brains:
            _brains[char_id].reset()
        else:
            store.get_store().clear_history(char_id)
        store.get_store().cancel_pending_actions(char_id)
    else:
        for b in _brains.values():
            b.reset()
        store.get_store().clear_history(None)
        store.get_store().cancel_pending_actions(None)
    return {"ok": True}


@app.get("/")
def index():
    return FileResponse(STATIC / "index.html")


app.mount("/static", StaticFiles(directory=STATIC), name="static")


def _get_brain(cid: str) -> Brain:
    return brain_for(cid)


def _set_active(cid: str) -> None:
    _active["char"] = castmod.get(cid).id


_turns = 0


def _log_ws_turn(user_text: str, reply_text: str, char_id: str, meta: dict | None = None) -> None:
    global _turns
    _turns += 1
    if user_text:
        _append("user", user_text, {"char": char_id})
    if reply_text:
        _append("agent", reply_text, {"char": char_id, **(meta or {})})


store.get_store().mark_stale_interrupted()
ws_live.register(app, get_brain=_get_brain, get_active_char=lambda: _active["char"], set_active_char=_set_active, log_turn=_log_ws_turn)
watch.register(app, broadcast_fn=ws_live.broadcast_event)

if __name__ == "__main__":
    import uvicorn

    host = os.environ.get("LIVE_TALK_HOST") or os.environ.get("LT_HOST") or "127.0.0.1"
    port = int(os.environ.get("LIVE_TALK_PORT") or os.environ.get("LT_PORT") or "8191")
    uvicorn.run(
        app,
        host=host,
        port=port,
        log_level="warning",
        access_log=True,
        timeout_graceful_shutdown=2,
    )