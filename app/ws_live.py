import asyncio
import base64
import json
import time
from contextlib import suppress

from fastapi import HTTPException, WebSocket, WebSocketDisconnect

import asr
import asr_rumble
import cast
import llm
import prosody
import store
import tools
import tts

_clients: dict[WebSocket, asyncio.Lock] = {}


def ws_client_count() -> int:
    return len(_clients)


async def broadcast_event(event: dict) -> None:
    items = list(_clients.items())
    if not items:
        return
    dead: list[WebSocket] = []

    async def _send_one(ws: WebSocket, lock: asyncio.Lock) -> None:
        async def _locked_send() -> None:
            async with lock:
                await ws.send_json(event)

        try:
            await asyncio.wait_for(_locked_send(), timeout=2.0)
        except Exception:
            dead.append(ws)
            with suppress(Exception):
                await asyncio.wait_for(ws.close(code=1011), timeout=0.5)

    await asyncio.gather(*(_send_one(ws, lock) for ws, lock in items), return_exceptions=True)
    for ws in dead:
        _clients.pop(ws, None)


def _cast_dicts() -> list[dict]:
    fn = getattr(cast, "as_dicts", None)
    if callable(fn):
        return fn()
    return [
        {
            "id": c.id,
            "name": c.name,
            "voice": c.voice,
            "tag": c.tag,
            "favorite": c.favorite,
        }
        for c in cast.CAST
    ]


def register(app, *, get_brain, get_active_char, set_active_char, log_turn):
    DB = store.get_store()

    async def broadcast(event: dict):
        await broadcast_event(event)

    async def on_task_update(task: dict):
        await broadcast({"type": "task_update", "task": task})

    async def transcribe_full(pcm: bytes, sr: int = 16000) -> tuple[str, float, float, str]:
        t0 = time.perf_counter()
        res = await asyncio.to_thread(asr_rumble.transcribe_pcm16, pcm, sr)
        if res is not None:
            text, audio_s = res
            return (
                (text or "").strip(),
                float(audio_s),
                round((time.perf_counter() - t0) * 1000.0, 1),
                "rumble-gpu",
            )
        text, audio_s = await asyncio.to_thread(asr.transcribe_pcm16, pcm, sr)
        eng_info = await asyncio.to_thread(asr_rumble.engine_status)
        engine = "remote-stt" if (eng_info.get("remote_ok") or eng_info.get("start9_ok")) else "local-cpu"
        return (
            (text or "").strip(),
            float(audio_s),
            round((time.perf_counter() - t0) * 1000.0, 1),
            engine,
        )

    async def handle_action_decision(action_id: str, approve: bool) -> tuple[int, dict]:
        if approve:
            claimed = DB.claim_pending_action(action_id)
            if claimed is None:
                existing = DB.get_action(action_id)
                if not existing:
                    return 404, {"ok": False, "error": "Not found"}
                return 409, {
                    "ok": False,
                    "error": f"Already {existing['status']}",
                    "action": existing,
                }
            await broadcast({"type": "action_updated", "action": claimed})
            try:
                ok, result, task = await tools.execute_approved_action(
                    DB, claimed, on_task_update=on_task_update
                )
            except Exception as exc:
                ok, result, task = False, f"Action failed: {exc}", None
                DB.update_action(action_id, "error", result)
            updated = DB.get_action(action_id)
            await broadcast({"type": "action_updated", "action": updated})
            return 200, {"ok": ok, "result": result, "action": updated, "task": task}
        rejected = DB.reject_pending_action(action_id, "Cancelled by owner.")
        if rejected is None:
            existing = DB.get_action(action_id)
            if not existing:
                return 404, {"ok": False, "error": "Not found"}
            return 409, {
                "ok": False,
                "error": f"Already {existing['status']}",
                "action": existing,
            }
        await broadcast({"type": "action_updated", "action": rejected})
        return 200, {
            "ok": True,
            "result": "Cancelled.",
            "action": rejected,
            "task": None,
        }

    @app.get("/api/state")
    async def api_state(char: str | None = None):
        cid = char or get_active_char()
        engines = await asyncio.to_thread(asr_rumble.engine_status)
        return {
            "char": cid,
            "cast": _cast_dicts(),
            "engines": engines,
            "brain": llm.MODEL,
            "history": DB.get_history(cid, limit=30),
            "actions": DB.list_actions(limit=15),
            "tasks": DB.list_tasks(limit=15),
        }

    @app.get("/api/engines")
    async def api_engines():
        stt = await asyncio.to_thread(asr_rumble.engine_status)
        return {
            "stt": stt,
            "brain": llm.MODEL,
            "vision": True,
            "ws_clients": len(_clients),
        }

    @app.get("/api/tasks")
    async def api_tasks():
        return {"tasks": DB.list_tasks(limit=15)}

    @app.post("/api/actions/{action_id}/confirm")
    async def api_confirm(action_id: str):
        code, res = await handle_action_decision(action_id, True)
        if code != 200:
            raise HTTPException(status_code=code, detail=res)
        return res

    @app.post("/api/actions/{action_id}/reject")
    async def api_reject(action_id: str):
        code, res = await handle_action_decision(action_id, False)
        if code != 200:
            raise HTTPException(status_code=code, detail=res)
        return res

    @app.websocket("/ws/live")
    async def ws_live(ws: WebSocket):
        await ws.accept()
        send_lock = asyncio.Lock()
        _clients[ws] = send_lock

        char_id = get_active_char()
        voice = cast.get(char_id).voice
        speed = 1.0
        turn_seq = 0
        active_task: asyncio.Task | None = None
        active_cancel: asyncio.Event | None = None
        partial_busy = False

        async def send(obj: dict):
            async with send_lock:
                await asyncio.wait_for(ws.send_json(obj), timeout=5.0)

        def valid_voice(v: str | None, fallback: str) -> str:
            if not isinstance(v, str) or not v:
                return fallback
            try:
                return v if v in tts.voices() else fallback
            except Exception:
                return fallback

        async def cancel_active(notify: bool = True):
            nonlocal active_task, active_cancel
            old_task = active_task
            old_cancel = active_cancel
            old_tid = turn_seq
            active_task = None
            active_cancel = None
            if old_cancel is not None:
                old_cancel.set()
            if old_task is not None and not old_task.done():
                old_task.cancel()
                with suppress(asyncio.CancelledError, asyncio.TimeoutError, Exception):
                    await asyncio.wait_for(asyncio.shield(old_task), timeout=0.35)
            if notify:
                await send({"type": "cancelled", "turn_id": old_tid})

        async def speak_one(tid: int, text: str, cancel_ev: asyncio.Event | None = None):
            if cancel_ev is not None and cancel_ev.is_set():
                return
            t0 = time.perf_counter()
            try:
                wav, _dur = await asyncio.to_thread(tts.wav_bytes, text, voice, speed)
            except Exception as exc:
                print(f"[ws-tts] speak_one error: {exc}", flush=True)
                return
            if cancel_ev is not None and cancel_ev.is_set():
                return
            tts_ms = (time.perf_counter() - t0) * 1000.0
            await send(
                {
                    "type": "audio_chunk",
                    "turn_id": tid,
                    "seq": 0,
                    "text": text,
                    "wav_b64": base64.b64encode(wav).decode("ascii"),
                    "tts_ms": tts_ms,
                }
            )

        async def run_turn_body(
            tid: int,
            user_text: str,
            cancel_ev: asyncio.Event,
            image_b64: str | None = None,
            stt_meta: dict | None = None,
        ):
            pending = DB.latest_pending_action(char_id)
            if pending and (time.time() - pending["ts"] < 300):
                dec = tools.parse_voice_confirmation(user_text)
                if dec in ("approve", "reject"):
                    code, res = await handle_action_decision(
                        pending["id"], dec == "approve"
                    )
                    reply = res.get("result") or "Done."
                    DB.add_message(char_id, "user", user_text)
                    DB.add_message(char_id, "assistant", reply)
                    brain = get_brain(char_id)
                    with suppress(Exception):
                        brain.history.append({"role": "user", "content": user_text})
                        brain.history.append({"role": "assistant", "content": reply})
                    await send({"type": "token", "turn_id": tid, "text": reply})
                    await speak_one(tid, reply, cancel_ev=cancel_ev)
                    await send({"type": "turn_done", "turn_id": tid, "text": reply})
                    return

            tts_q: asyncio.Queue = asyncio.Queue(maxsize=8)

            async def tts_worker():
                while True:
                    item = await tts_q.get()
                    if item is None or cancel_ev.is_set():
                        return
                    seq, sentence = item
                    if cancel_ev.is_set():
                        return
                    t0 = time.perf_counter()
                    try:
                        wav, _dur = await asyncio.to_thread(
                            tts.wav_bytes, sentence, voice, speed
                        )
                    except Exception as exc:
                        print(f"[ws-tts] error: {exc}", flush=True)
                        continue
                    if cancel_ev.is_set():
                        return
                    tts_ms = (time.perf_counter() - t0) * 1000.0
                    await send(
                        {
                            "type": "audio_chunk",
                            "turn_id": tid,
                            "seq": seq,
                            "text": sentence,
                            "wav_b64": base64.b64encode(wav).decode("ascii"),
                            "tts_ms": tts_ms,
                        }
                    )

            worker = asyncio.create_task(tts_worker())
            sent_i = 0
            try:
                async for ev in get_brain(char_id).stream_turn(
                    user_text, image_b64=image_b64, cancel_event=cancel_ev
                ):
                    if cancel_ev.is_set():
                        return
                    kind = ev.get("type")
                    if kind == "token":
                        await send(
                            {"type": "token", "turn_id": tid, "text": ev["text"]}
                        )
                    elif kind == "sentence":
                        await tts_q.put((sent_i, ev["text"]))
                        sent_i += 1
                    elif kind in ("tool_start", "tool_done", "action_pending"):
                        payload = dict(ev)
                        payload["turn_id"] = tid
                        await send(payload)
                    elif kind == "cancelled":
                        return
                    elif kind == "full":
                        await tts_q.put(None)
                        with suppress(asyncio.CancelledError, Exception):
                            await worker
                        if cancel_ev.is_set():
                            return
                        log_turn(
                            user_text,
                            ev["text"],
                            char_id,
                            {
                                "ttft_ms": ev.get("ttft_ms"),
                                "tools": ev.get("tools_used", []),
                            },
                        )
                        await send(
                            {
                                "type": "turn_done",
                                "turn_id": tid,
                                "text": ev["text"],
                                "ttft_ms": ev.get("ttft_ms"),
                                "total_ms": ev.get("total_ms"),
                                "tools_used": ev.get("tools_used", []),
                                "stt": stt_meta,
                            }
                        )
                    elif kind == "error":
                        worker.cancel()
                        with suppress(asyncio.CancelledError, Exception):
                            await worker
                        await send(
                            {
                                "type": "error",
                                "turn_id": tid,
                                "message": ev["message"],
                            }
                        )
            finally:
                if not worker.done():
                    worker.cancel()
                    with suppress(asyncio.CancelledError, Exception):
                        await worker

        async def start_text_turn(user_text: str, image_b64: str | None = None):
            nonlocal turn_seq, active_task, active_cancel
            await cancel_active(notify=False)
            turn_seq += 1
            tid = turn_seq
            cancel_ev = asyncio.Event()
            active_cancel = cancel_ev
            await send(
                {
                    "type": "user_transcript",
                    "turn_id": tid,
                    "text": user_text,
                    "stt_ms": 0,
                    "engine": "text",
                    "has_vision": bool(image_b64),
                }
            )
            active_task = asyncio.create_task(
                run_turn_body(tid, user_text, cancel_ev, image_b64=image_b64)
            )

        async def start_audio_turn(raw: bytes, image_b64: str | None = None):
            nonlocal turn_seq, active_task, active_cancel
            await cancel_active(notify=False)
            turn_seq += 1
            tid = turn_seq
            cancel_ev = asyncio.Event()
            active_cancel = cancel_ev

            async def _audio_flow():
                (text, audio_s, stt_ms, engine), pros = await asyncio.gather(
                    transcribe_full(raw),
                    asyncio.to_thread(prosody.analyze_audio_bytes, raw),
                )
                if cancel_ev.is_set():
                    return
                if not text:
                    await send({"type": "stt_empty", "stt_ms": stt_ms, "engine": engine})
                    return
                ptag = (pros or {}).get("prompt_tag", "")
                await send(
                    {
                        "type": "user_transcript",
                        "turn_id": tid,
                        "text": text,
                        "stt_ms": stt_ms,
                        "audio_s": audio_s,
                        "engine": engine,
                        "prosody": pros or {},
                        "has_vision": bool(image_b64),
                    }
                )
                llm_text = f"{ptag} {text}".strip() if ptag else text
                await run_turn_body(
                    tid,
                    llm_text,
                    cancel_ev,
                    image_b64=image_b64,
                    stt_meta={"stt_ms": stt_ms, "audio_s": audio_s, "engine": engine, "prosody": pros or {}},
                )

            active_task = asyncio.create_task(_audio_flow())

        try:
            while True:
                try:
                    raw_msg = await ws.receive_text()
                except WebSocketDisconnect:
                    break
                except Exception:
                    await send({"type": "error", "message": "Text JSON frames required."})
                    continue
                try:
                    msg = json.loads(raw_msg)
                except Exception:
                    await send({"type": "error", "message": "Invalid JSON."})
                    continue
                if not isinstance(msg, dict):
                    await send({"type": "error", "message": "Expected JSON object."})
                    continue
                mtype = msg.get("type")

                if mtype == "hello":
                    if msg.get("char"):
                        try:
                            c = cast.get(str(msg["char"]))
                            char_id = c.id
                            voice = c.voice
                            set_active_char(char_id)
                        except Exception:
                            pass
                    voice = valid_voice(msg.get("voice"), voice)
                    if msg.get("speed") is not None:
                        try:
                            speed = max(0.7, min(1.4, float(msg["speed"])))
                        except Exception:
                            pass
                    asyncio.create_task(
                        asyncio.to_thread(
                            lambda: asr_rumble.touch() or asr_rumble.start_warm()
                        )
                    )
                    engines = await asyncio.to_thread(asr_rumble.engine_status)
                    await send(
                        {
                            "type": "init",
                            "char": char_id,
                            "voice": voice,
                            "speed": speed,
                            "cast": _cast_dicts(),
                            "engines": engines,
                            "brain": llm.MODEL,
                            "history": DB.get_history(char_id, limit=30),
                            "actions": DB.list_actions(limit=15, char_id=char_id),
                            "tasks": DB.list_tasks(limit=15),
                        }
                    )

                elif mtype == "partial_audio":
                    if partial_busy:
                        continue
                    b64 = msg.get("pcm_b64", "")
                    if not isinstance(b64, str) or not b64 or len(b64) > 2_200_000:
                        continue
                    try:
                        raw = base64.b64decode(b64, validate=True)
                    except Exception:
                        continue
                    if not raw or len(raw) > 1_500_000:
                        continue
                    if len(raw) % 2:
                        raw = raw[:-1]
                    if not raw:
                        continue
                    partial_busy = True

                    async def _partial(pcm: bytes):
                        nonlocal partial_busy
                        try:
                            res = await asyncio.to_thread(
                                asr_rumble.transcribe_partial_pcm16, pcm, 16000
                            )
                            if res and res[0]:
                                await send(
                                    {
                                        "type": "partial_transcript",
                                        "text": res[0],
                                        "engine": "rumble-gpu",
                                    }
                                )
                        except Exception as exc:
                            print(f"[ws-partial] error: {exc}", flush=True)
                        finally:
                            partial_busy = False

                    asyncio.create_task(_partial(raw))

                elif mtype == "audio_turn":
                    b64 = msg.get("pcm_b64", "")
                    if not isinstance(b64, str) or not b64 or len(b64) > 5_600_000:
                        await send(
                            {"type": "error", "message": "Audio too large or empty."}
                        )
                        continue
                    try:
                        raw = base64.b64decode(b64, validate=True)
                    except Exception:
                        await send(
                            {"type": "error", "message": "Invalid audio encoding."}
                        )
                        continue
                    if not raw or len(raw) > 4_000_000:
                        await send(
                            {"type": "error", "message": "Audio too large or empty."}
                        )
                        continue
                    if len(raw) % 2:
                        raw = raw[:-1]
                    if not raw:
                        await send(
                            {"type": "error", "message": "Audio too large or empty."}
                        )
                        continue
                    image_b64 = msg.get("image_b64")
                    if not isinstance(image_b64, str) or len(image_b64) > 800_000:
                        image_b64 = None
                    await start_audio_turn(raw, image_b64=image_b64)

                elif mtype == "text_turn":
                    raw_text = msg.get("text")
                    if not isinstance(raw_text, str):
                        await send({"type": "error", "message": "Invalid text."})
                        continue
                    text = raw_text.strip()
                    if not text:
                        continue
                    if len(text) > 8000:
                        await send({"type": "error", "message": "Message too long (max 8000 chars)."})
                        continue
                    image_b64 = msg.get("image_b64")
                    if not isinstance(image_b64, str) or len(image_b64) > 800_000:
                        image_b64 = None
                    await start_text_turn(text, image_b64=image_b64)

                elif mtype == "cancel":
                    await cancel_active(notify=True)

                elif mtype == "confirm_action":
                    action_id = msg.get("id")
                    if not isinstance(action_id, str) or not action_id:
                        await send(
                            {"type": "error", "message": "Missing action id."}
                        )
                        continue
                    approve = bool(msg.get("approve"))
                    want_speak = bool(msg.get("speak", True))

                    async def _do_confirm(aid: str, app_flag: bool, do_speak: bool):
                        nonlocal turn_seq
                        code, res = await handle_action_decision(aid, app_flag)
                        await send({"type": "action_result", "code": code, **res})
                        if do_speak and code == 200:
                            turn_seq += 1
                            await speak_one(turn_seq, res.get("result") or "Done.")

                    asyncio.create_task(_do_confirm(action_id, approve, want_speak))

                elif mtype == "set_char":
                    await cancel_active(notify=False)
                    cid = msg.get("char")
                    if not isinstance(cid, str) or not cid:
                        await send({"type": "error", "message": "Unknown character."})
                        continue
                    try:
                        c = cast.get(cid)
                        char_id = c.id
                        voice = c.voice
                        set_active_char(char_id)
                        await send(
                            {
                                "type": "char_changed",
                                "char": char_id,
                                "voice": voice,
                                "history": DB.get_history(char_id, limit=30),
                                "actions": DB.list_actions(limit=15, char_id=char_id),
                            }
                        )
                    except Exception:
                        await send({"type": "error", "message": "Unknown character."})

                elif mtype in ("set_voice", "set_speed"):
                    voice = valid_voice(msg.get("voice"), voice)
                    if msg.get("speed") is not None:
                        try:
                            speed = max(0.7, min(1.4, float(msg["speed"])))
                        except Exception:
                            pass

                elif mtype == "reset":
                    await cancel_active(notify=False)
                    get_brain(char_id).reset()
                    DB.cancel_pending_actions(char_id)
                    await send({"type": "reset_done"})

                elif mtype == "ping":
                    await send({"type": "pong", "ts": time.time()})

        except WebSocketDisconnect:
            pass
        except Exception as exc:
            print(f"[ws] error: {exc}", flush=True)
        finally:
            _clients.pop(ws, None)
            with suppress(Exception):
                await cancel_active(notify=False)