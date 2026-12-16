"""Streaming chat client for the live talk brain.

Keeps the running conversation. Streams sentence-chunks so TTS can start
before the model has finished the whole reply.
"""
from __future__ import annotations

import asyncio
import json
import math
import os
import re
import time
import urllib.request

import httpx

import facts as facts_mod
import tools
from store import get_store


def _resolve_llm_url() -> str:
    raw = (os.environ.get("LIVE_TALK_LLM_URL") or "http://127.0.0.1:8888/v1").strip()
    if not raw:
        raw = "http://127.0.0.1:8888/v1"
    if not raw.rstrip("/").endswith("/chat/completions"):
        raw = raw.rstrip("/") + "/chat/completions"
    return raw


URL = _resolve_llm_url()
BRAIN = URL
MODEL = (os.environ.get("LIVE_TALK_LLM_MODEL") or "local-model").strip() or "local-model"
API_KEY = (os.environ.get("LIVE_TALK_LLM_API_KEY") or "").strip()


def _auth_headers() -> dict:
    headers = {"Content-Type": "application/json"}
    if API_KEY:
        headers["Authorization"] = f"Bearer {API_KEY}"
    return headers


# Sentence boundary: end punctuation followed by space or end, not inside a number.
_SENT = re.compile(r"(?<=[.!?])\s+|(?<=[.!?])$")

_MD_BOLD = re.compile(r"\*\*|__")
_MD_CODE = re.compile(r"`")
_MD_HEAD = re.compile(r"^\s*#{1,6}\s+", re.MULTILINE)
_MD_BULLET = re.compile(r"^\s*[-*]\s+", re.MULTILINE)
_URL_RE = re.compile(r"https?://\S+")
_SPACES = re.compile(r"[ \t]+")

# --- Leaked DSML / tool-XML markup handling -------------------------------
_DSML_START_RE = re.compile(
    r"<(?:/?[｜|]DSML[｜|]|/?function_calls\b|/?tool_call\b|/?invoke\b)",
    re.IGNORECASE,
)

_DSML_COMPLETE_RE = re.compile(
    r"<[｜|]DSML[｜|][^>]*calls>[\s\S]*?</[｜|]DSML[｜|][^>]*calls>"
    r"|<[｜|]DSML[｜|][^>]*invoke[^>]*>[\s\S]*?</[｜|]DSML[｜|][^>]*invoke>"
    r"|<function_calls>[\s\S]*?</function_calls>"
    r"|<tool_call>[\s\S]*?</tool_call>"
    r"|<invoke\b[^>]*>[\s\S]*?</invoke>",
    re.IGNORECASE,
)

_DSML_TRAILING_RE = re.compile(
    r"<[｜|]DSML[｜|][\s\S]*$"
    r"|</?function_calls\b[\s\S]*$"
    r"|</?tool_call\b[\s\S]*$"
    r"|</?invoke\b[\s\S]*$"
    r"|<(?:/?[｜|]DSML(?:[｜|][\s\S]*)?)$",
    re.IGNORECASE,
)

_DSML_PREFIX_MARKERS = (
    "<｜dsml｜",
    "<|dsml|",
    "<function_calls",
    "<tool_call",
    "<invoke",
    "</｜dsml｜",
    "</|dsml|",
    "</function_calls",
    "</tool_call",
    "</invoke",
)

_DSML_INVOKE_RE = re.compile(
    r"<[｜|]DSML[｜|]\s*invoke\s+name=\"([^\"]+)\"[^>]*>([\s\S]*?)</[｜|]DSML[｜|]\s*invoke>"
    r"|<invoke\s+name=\"([^\"]+)\"[^>]*>([\s\S]*?)</invoke>",
    re.IGNORECASE,
)

_DSML_PARAM_RE = re.compile(
    r"<[｜|]DSML[｜|]\s*parameter\s+name=\"([^\"]+)\"(?:\s+string=\"(true|false)\")?[^>]*>"
    r"([\s\S]*?)</[｜|]DSML[｜|]\s*parameter>"
    r"|<parameter\s+name=\"([^\"]+)\"(?:\s+string=\"(true|false)\")?[^>]*>"
    r"([\s\S]*?)</parameter>",
    re.IGNORECASE,
)

_TOOL_CALL_JSON_RE = re.compile(
    r"<tool_call>\s*(\{[\s\S]*?\})\s*</tool_call>",
    re.IGNORECASE,
)


def _strip_dsml(text: str) -> str:
    """Remove complete and unclosed trailing DSML/tool-XML markup."""
    if not text:
        return ""
    s = _DSML_COMPLETE_RE.sub("", text)
    s = _DSML_TRAILING_RE.sub("", s)
    s = re.sub(r"\n{3,}", "\n\n", s)
    return s.strip()


def _is_partial_dsml_prefix(text: str) -> bool:
    """True if text looks like a truncated DSML/XML prefix at EOF."""
    if not text:
        return False
    s = text.strip().lower()
    if len(s) < 2 or not s.startswith("<"):
        return False
    return any(marker.startswith(s) for marker in _DSML_PREFIX_MARKERS)


def _split_safe_stream(pending: str) -> tuple[str, str, bool]:
    """Split pending stream text into (safe_piece, remainder, hit_dsml).

    If a DSML start marker is present, everything before it is safe and the
    rest is suppressed (hit_dsml=True). If the tail looks like a partial DSML
    prefix, hold it back until more text arrives.
    """
    m = _DSML_START_RE.search(pending)
    if m:
        return pending[:m.start()], "", True
    lt = pending.rfind("<")
    if lt != -1 and len(pending) - lt <= 24:
        tail = pending[lt:].lower()
        if any(marker.startswith(tail) for marker in _DSML_PREFIX_MARKERS):
            return pending[:lt], pending[lt:], False
    return pending, "", False


def _parse_leaked_dsml(raw_text: str, round_idx: int) -> list[dict]:
    """Recover tool calls from leaked DSML/tool-XML markup in model text."""
    calls: list[dict] = []
    if not raw_text:
        return calls

    for m in _DSML_INVOKE_RE.finditer(raw_text):
        name = m.group(1) or m.group(3) or ""
        body = m.group(2) if m.group(2) is not None else (m.group(4) or "")
        if not name:
            continue
        args: dict = {}
        for pm in _DSML_PARAM_RE.finditer(body):
            pname = pm.group(1) or pm.group(4) or ""
            str_flag = (pm.group(2) or pm.group(5) or "").lower()
            val = pm.group(3) if pm.group(3) is not None else (pm.group(6) or "")
            if not pname:
                continue
            parsed = val
            stripped = val.strip()
            should_parse = False
            if str_flag == "false":
                should_parse = True
            elif str_flag != "true":
                if stripped.startswith("[") or stripped.startswith("{"):
                    should_parse = True
                elif stripped in ("true", "false", "null"):
                    should_parse = True
                else:
                    try:
                        int(stripped)
                        should_parse = True
                    except (ValueError, TypeError):
                        try:
                            float(stripped)
                            should_parse = True
                        except (ValueError, TypeError):
                            should_parse = False
            if should_parse:
                try:
                    parsed = json.loads(stripped)
                except (json.JSONDecodeError, TypeError):
                    parsed = val
            if isinstance(parsed, float) and not math.isfinite(parsed):
                continue
            args[pname] = parsed
        calls.append({"name": name, "arguments": args})

    for m in _TOOL_CALL_JSON_RE.finditer(raw_text):
        try:
            obj = json.loads(m.group(1))
        except (json.JSONDecodeError, TypeError):
            continue
        if not isinstance(obj, dict):
            continue
        name = obj.get("name") or ""
        args = obj.get("arguments") or {}
        if isinstance(args, str):
            try:
                args = json.loads(args)
            except (json.JSONDecodeError, TypeError):
                args = {}
        if not isinstance(args, dict):
            args = {}
        if isinstance(name, str) and name:
            calls.append({"name": name, "arguments": args})

    out: list[dict] = []
    idx = 0
    for c in calls:
        name = c["name"]
        if not isinstance(name, str):
            continue
        if name not in tools.READ_ONLY_TOOLS and name not in tools.WRITE_TOOLS:
            continue
        try:
            serialized = json.dumps(c["arguments"], allow_nan=False)
        except (ValueError, TypeError):
            continue
        out.append({
            "id": f"dsml_{round_idx}_{idx}",
            "type": "function",
            "function": {"name": name, "arguments": serialized},
        })
        idx += 1
    return out


def _clean_for_speech(text: str) -> str:
    """Strip markdown/URLs so TTS reads clean prose."""
    if not text:
        return ""
    s = _strip_dsml(text)
    s = _MD_BOLD.sub("", s)
    s = _MD_CODE.sub("", s)
    s = _MD_HEAD.sub("", s)
    s = _MD_BULLET.sub("", s)
    s = _URL_RE.sub("", s)
    s = _SPACES.sub(" ", s)
    return s.strip()


class Brain:
    def __init__(self, system: str, char_id: str = "assistant", store=None,
                 model: str = MODEL, url: str = URL, facts=None):
        self.url = url
        self.model = model
        self.system = system
        self.char_id = char_id
        self.store = store or get_store()
        self.facts = facts
        self._lock = asyncio.Lock()
        self.history: list[dict] = []
        for m in self.store.get_history(self.char_id, limit=24):
            content = m["content"]
            if m["role"] == "assistant":
                content = _strip_dsml(content)
                if not content:
                    content = "(completed)"
            self.history.append({"role": m["role"], "content": content})
        self._heal_trailing_user(persist=False)

    def _heal_trailing_user(self, persist: bool = True) -> None:
        """Ensure history never ends with a dangling user message."""
        if self.history and self.history[-1].get("role") == "user":
            self.history.append({"role": "assistant", "content": "[interrupted]"})
            if persist:
                try:
                    self.store.add_message(self.char_id, "assistant", "[interrupted]")
                except Exception:
                    pass

    def reset(self) -> None:
        self.history = []
        self.store.clear_history(self.char_id)
        self.store.cancel_pending_actions(self.char_id)

    def snapshot(self) -> list[dict]:
        return list(self.history)

    def _sys_msgs(self) -> list[dict]:
        # Merge base persona + live facts into a SINGLE system message:
        # Some multimodal OpenAI-compatible servers misplace vision tokens when 2 system messages + tools + image_url are sent.
        parts = [self.system]
        try:
            f = self.facts() if self.facts else facts_mod.facts()
            if f:
                parts.append(f)
        except Exception:
            pass
        return [{"role": "system", "content": "\n\n".join(parts)}]

    def stream(self, user_text: str):
        """Legacy sync generator: yield (kind, text). kind = 'sentence' or 'full'."""
        self._heal_trailing_user(persist=True)
        user_msg = {"role": "user", "content": user_text}
        self.history.append(user_msg)
        self.store.add_message(self.char_id, "user", user_text)
        turn_closed = False
        said = ""
        try:
            msgs = self._sys_msgs() + self.history[-24:]
            body = json.dumps(
                {
                    "model": self.model,
                    "messages": msgs,
                    "max_tokens": 400,
                    "temperature": 0.75,
                    "stream": True,
                }
            ).encode()
            req = urllib.request.Request(
                self.url, data=body, headers=_auth_headers()
            )
            buf = ""
            pending = ""
            suppress_dsml = False
            with urllib.request.urlopen(req, timeout=180) as r:
                for raw in r:
                    line = raw.decode("utf-8", "replace").strip()
                    if not line.startswith("data: "):
                        continue
                    data = line[6:]
                    if data == "[DONE]":
                        break
                    try:
                        j = json.loads(data)
                    except json.JSONDecodeError:
                        continue
                    piece = ((j.get("choices") or [{}])[0].get("delta") or {}).get("content")
                    if not piece:
                        continue
                    if suppress_dsml:
                        continue
                    pending += piece
                    safe_piece, pending, hit_dsml = _split_safe_stream(pending)
                    if hit_dsml:
                        suppress_dsml = True
                    if not safe_piece:
                        continue
                    buf += safe_piece
                    parts = _SENT.split(buf)
                    if len(parts) > 1:
                        for s in parts[:-1]:
                            s = _strip_dsml(s).strip()
                            if len(s) >= 2:
                                said += s + " "
                                yield ("sentence", s)
                        buf = parts[-1]
            if not suppress_dsml and pending:
                if not _is_partial_dsml_prefix(pending):
                    buf += _strip_dsml(pending)
            tail = _strip_dsml(buf).strip()
            if tail:
                said += tail
                yield ("sentence", tail)
            final = _strip_dsml(said).strip()
            if not final:
                final = "Sorry, I hit a snag on that — tell me what you want me to do."
                yield ("sentence", final)
            self.history.append({"role": "assistant", "content": final})
            self.store.add_message(self.char_id, "assistant", final)
            turn_closed = True
            yield ("full", final)
        finally:
            if not turn_closed:
                if self.history and self.history[-1] is user_msg:
                    partial = _strip_dsml(said).strip()
                    inter = (partial + " [interrupted]").strip()
                    self.history.append({"role": "assistant", "content": inter})
                    try:
                        self.store.add_message(self.char_id, "assistant", inter)
                    except Exception:
                        pass
                    turn_closed = True

    def say_stream(self, user_text: str):
        """Backwards-compatible alias for stream()."""
        return self.stream(user_text)

    async def stream_turn(self, user_text: str, *, image_b64: str | None = None,
                          cancel_event: asyncio.Event | None = None):
        """Async generator yielding structured events for Live Talk v2."""
        t0 = time.monotonic()
        ttft_ms: int | None = None
        tools_used: list[str] = []
        final_text = ""
        all_spoken_parts: list[str] = []
        partial_spoken = ""
        user_msg = {"role": "user", "content": user_text}
        turn_closed = False

        if image_b64:
            data_url = image_b64 if image_b64.startswith("data:") else (
                f"data:image/jpeg;base64,{image_b64}"
            )
            user_content = [
                {"type": "image_url", "image_url": {"url": data_url}},
                {"type": "text", "text": user_text},
            ]
        else:
            user_content = user_text

        async with self._lock:
            self._heal_trailing_user(persist=True)
            messages: list[dict] = self._sys_msgs() + self.history[-24:]
            messages.append({"role": "user", "content": user_content})

            self.store.add_message(
                self.char_id, "user", user_text, has_vision=bool(image_b64)
            )
            self.history.append(user_msg)

        timeout = httpx.Timeout(120.0, connect=10.0)
        had_prior_text = False
        try:
            async with httpx.AsyncClient(timeout=timeout) as client:
                for _round in range(13):
                    allow_tools = _round < 12
                    payload = {
                        "model": self.model,
                        "messages": messages,
                        "stream": True,
                        "temperature": 0.65,
                        "max_tokens": 600,
                    }
                    if allow_tools:
                        payload["tools"] = tools.TOOL_SCHEMAS
                        payload["tool_choice"] = "auto"
                    buf = ""
                    pending = ""
                    suppress_dsml = False
                    raw_round_text = ""
                    spoken_round_text = ""
                    tool_calls: dict[int, dict] = {}
                    need_sep = had_prior_text

                    async with client.stream("POST", self.url, json=payload, headers=_auth_headers()) as resp:
                        resp.raise_for_status()
                        async for raw in resp.aiter_lines():
                            if cancel_event is not None and cancel_event.is_set():
                                async with self._lock:
                                    if not turn_closed and self.history and self.history[-1] is user_msg:
                                        inter = (
                                            " ".join(all_spoken_parts + [spoken_round_text]).strip()
                                            + " [interrupted]"
                                        ).strip()
                                        self.history.append({"role": "assistant", "content": inter})
                                        self.store.add_message(self.char_id, "assistant", inter)
                                        turn_closed = True
                                yield {"type": "cancelled"}
                                return
                            line = raw.strip()
                            if not line.startswith("data: "):
                                continue
                            data = line[6:]
                            if data == "[DONE]":
                                break
                            try:
                                j = json.loads(data)
                            except json.JSONDecodeError:
                                continue
                            delta = (j.get("choices") or [{}])[0].get("delta", {}) or {}

                            piece = delta.get("content")
                            if piece:
                                raw_round_text += piece
                                if not suppress_dsml:
                                    pending += piece
                                    safe_piece, pending, hit_dsml = _split_safe_stream(pending)
                                    suppress_dsml = hit_dsml
                                    if safe_piece:
                                        if ttft_ms is None:
                                            ttft_ms = int((time.monotonic() - t0) * 1000)
                                        if need_sep and not safe_piece[0].isspace():
                                            safe_piece = " " + safe_piece
                                        need_sep = False
                                        had_prior_text = True
                                        spoken_round_text += safe_piece
                                        partial_spoken += safe_piece
                                        buf += safe_piece
                                        yield {"type": "token", "text": safe_piece}
                                        parts = _SENT.split(buf)
                                        if len(parts) > 1:
                                            for s in parts[:-1]:
                                                cleaned = _clean_for_speech(s)
                                                if len(cleaned) >= 2:
                                                    yield {"type": "sentence", "text": cleaned}
                                            buf = parts[-1]

                            for tc in delta.get("tool_calls") or []:
                                idx = tc.get("index", 0)
                                slot = tool_calls.setdefault(
                                    idx,
                                    {"id": "", "type": "function",
                                     "function": {"name": "", "arguments": ""}},
                                )
                                if tc.get("id"):
                                    slot["id"] = tc["id"]
                                fn = tc.get("function") or {}
                                if fn.get("name"):
                                    slot["function"]["name"] += fn["name"]
                                if fn.get("arguments"):
                                    slot["function"]["arguments"] += fn["arguments"]

                    if allow_tools and not tool_calls and suppress_dsml:
                        recovered = _parse_leaked_dsml(raw_round_text, _round)
                        if recovered:
                            tool_calls = {i: tc for i, tc in enumerate(recovered)}

                    if tool_calls and allow_tools:
                        cleaned_round = _strip_dsml(spoken_round_text).strip()
                        if cleaned_round:
                            all_spoken_parts.append(cleaned_round)
                        ordered = [tool_calls[i] for i in sorted(tool_calls)]
                        messages.append({
                            "role": "assistant",
                            "content": cleaned_round or None,
                            "tool_calls": ordered,
                        })
                        for tc in ordered:
                            name = tc["function"]["name"]
                            try:
                                parsed_args = json.loads(tc["function"]["arguments"] or "{}")
                                args = parsed_args if isinstance(parsed_args, dict) else {}
                            except (json.JSONDecodeError, TypeError):
                                args = {}
                            if name in tools.READ_ONLY_TOOLS:
                                label = tools.TOOL_LABELS.get(name, name)
                                tools_used.append(name)
                                yield {"type": "tool_start", "tool": name, "label": label}
                                res = await tools.execute_read_tool(name, args)
                                if cancel_event is not None and cancel_event.is_set():
                                    async with self._lock:
                                        if not turn_closed and self.history and self.history[-1] is user_msg:
                                            inter = (
                                                " ".join(all_spoken_parts).strip()
                                                + " [interrupted]"
                                            ).strip()
                                            self.history.append({"role": "assistant", "content": inter})
                                            self.store.add_message(self.char_id, "assistant", inter)
                                            turn_closed = True
                                    yield {"type": "cancelled"}
                                    return
                                yield {
                                    "type": "tool_done",
                                    "tool": name,
                                    "label": label,
                                    "ok": bool(res.get("ok")),
                                    "summary": res.get("summary", ""),
                                    "sources": (res.get("sources") or [])[:5],
                                }
                                text_ctx = (
                                    res.get("context")
                                    or res.get("summary")
                                    or "No result."
                                )
                                img_url = res.get("image_url")
                                if img_url:
                                    # Keep only the latest tool screenshot in messages to protect KV headroom.
                                    for prev in messages:
                                        if prev.get("role") == "tool" and isinstance(prev.get("content"), list):
                                            prev_txt = " ".join(
                                                p.get("text", "")
                                                for p in prev["content"]
                                                if isinstance(p, dict) and p.get("type") == "text"
                                            ).strip()
                                            prev["content"] = prev_txt or "(earlier screenshot omitted)"
                                    tool_content: object = [
                                        {"type": "image_url", "image_url": {"url": img_url}},
                                        {"type": "text", "text": text_ctx},
                                    ]
                                else:
                                    tool_content = text_ctx
                                messages.append({
                                    "role": "tool",
                                    "tool_call_id": tc["id"],
                                    "content": tool_content,
                                })
                            elif name in tools.WRITE_TOOLS:
                                tools_used.append(name)
                                summary = tools.describe_write_action(name, args)
                                action = self.store.create_action(
                                    self.char_id, name, args, summary
                                )
                                yield {"type": "action_pending", "action": action}
                                messages.append({
                                    "role": "tool",
                                    "tool_call_id": tc["id"],
                                    "content": (
                                        f"Pending owner confirmation (id={action['id']}): "
                                        f"{action['summary']}. Briefly ask the owner to "
                                        "tap Confirm on screen or say yes."
                                    ),
                                })
                            else:
                                messages.append({
                                    "role": "tool",
                                    "tool_call_id": tc["id"],
                                    "content": f"Unknown tool: {name}",
                                })
                        if _round == 11:
                            limit_note = (
                                "\n[Tool limit reached. Do not output XML or tool calls. "
                                "Reply in one short plain English sentence summarizing what happened.]"
                            )
                            for msg in reversed(messages):
                                if msg.get("role") == "tool":
                                    if isinstance(msg.get("content"), list):
                                        msg["content"].append({"type": "text", "text": limit_note})
                                    else:
                                        msg["content"] = (msg.get("content") or "") + limit_note
                                    break
                        continue

                    if not suppress_dsml and pending:
                        if not _is_partial_dsml_prefix(pending):
                            tail_piece = _strip_dsml(pending)
                            if tail_piece:
                                if ttft_ms is None:
                                    ttft_ms = int((time.monotonic() - t0) * 1000)
                                if need_sep and not tail_piece[0].isspace():
                                    tail_piece = " " + tail_piece
                                need_sep = False
                                had_prior_text = True
                                spoken_round_text += tail_piece
                                partial_spoken += tail_piece
                                buf += tail_piece
                                yield {"type": "token", "text": tail_piece}
                    tail = _clean_for_speech(buf)
                    if tail:
                        yield {"type": "sentence", "text": tail}
                    cleaned_round = _strip_dsml(spoken_round_text).strip()
                    if cleaned_round:
                        all_spoken_parts.append(cleaned_round)
                    final_text = " ".join(all_spoken_parts).strip()
                    if not final_text:
                        fallback_msg = (
                            "Done — check the screen and tell me what you want next."
                            if tools_used
                            else "Sorry, I hit a snag on that — tell me what you want me to do."
                        )
                        tok_msg = (" " + fallback_msg) if need_sep else fallback_msg
                        final_text = fallback_msg
                        yield {"type": "token", "text": tok_msg}
                        yield {"type": "sentence", "text": fallback_msg}
                    break

            total_ms = int((time.monotonic() - t0) * 1000)
            async with self._lock:
                if not turn_closed and self.history and self.history[-1] is user_msg:
                    self.store.add_message(
                        self.char_id, "assistant", final_text,
                        meta={"tools": tools_used, "ttft_ms": ttft_ms},
                    )
                    self.history.append({"role": "assistant", "content": final_text})
                    turn_closed = True
            yield {
                "type": "full",
                "text": final_text,
                "ttft_ms": ttft_ms,
                "total_ms": total_ms,
                "tools_used": tools_used,
            }
        except asyncio.CancelledError:
            async with self._lock:
                if not turn_closed and self.history and self.history[-1] is user_msg:
                    partial = _strip_dsml(partial_spoken).strip()
                    inter = (partial + " [interrupted]").strip()
                    self.history.append({"role": "assistant", "content": inter})
                    try:
                        self.store.add_message(self.char_id, "assistant", inter)
                    except Exception:
                        pass
                    turn_closed = True
            raise
        except Exception as exc:
            async with self._lock:
                if not turn_closed and self.history and self.history[-1] is user_msg:
                    self.history.append({"role": "assistant", "content": "[error]"})
                    try:
                        self.store.add_message(self.char_id, "assistant", "[error]")
                    except Exception:
                        pass
                    turn_closed = True
            yield {"type": "error", "message": str(exc)}
            return
        finally:
            if not turn_closed:
                if self.history and self.history[-1] is user_msg:
                    partial = _strip_dsml(partial_spoken).strip()
                    inter = (partial + " [interrupted]").strip()
                    self.history.append({"role": "assistant", "content": inter})
                    try:
                        self.store.add_message(self.char_id, "assistant", inter)
                    except Exception:
                        pass
                    turn_closed = True