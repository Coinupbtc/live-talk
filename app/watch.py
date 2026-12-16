import asyncio
import json
import os
import re
import shlex
import signal
import subprocess
import threading
import time
from collections import deque
from pathlib import Path
from typing import Any, Callable

import httpx
from fastapi import HTTPException, Request
from fastapi.responses import JSONResponse, Response, StreamingResponse
from starlette.background import BackgroundTask

PROJECTS_ROOT = Path(os.environ.get('LIVE_TALK_PROJECTS_DIR', '~/projects')).expanduser().resolve()
DESKTOP_BASE = (os.environ.get('LIVE_TALK_DESKTOP_URL') or os.environ.get('LT_DESKTOP_URL') or 'http://127.0.0.1:8795').rstrip('/')
DESKTOP_TOKEN_PATH = Path(os.environ.get('LIVE_TALK_DESKTOP_TOKEN_PATH', '~/.config/live-talk/desktop-screen.token')).expanduser()
SECRET_FILE_RE = re.compile(
    r'(^|/)\.env(\.|$)|secret|token|key|credential|\.pem$|\.p12$|\.pfx$|\.key$|id_ed25519|id_rsa',
    re.I,
)
REPO_NAME_RE = re.compile(r'^[A-Za-z0-9._-]{1,120}$')
PREVIEW_PATH_RE = re.compile(r'^/[^\s\x00-\x1f\x7f]*$')


def _load_preview_presets() -> list[dict[str, str]]:
    raw = os.environ.get('LIVE_TALK_PREVIEW_PRESETS_JSON', '').strip()
    if not raw:
        return []
    try:
        data = json.loads(raw)
    except Exception:
        return []
    if not isinstance(data, list):
        return []
    out: list[dict[str, str]] = []
    for item in data:
        if not isinstance(item, dict):
            continue
        pid = str(item.get('id', '')).strip()
        name = str(item.get('name', '')).strip()
        path = str(item.get('path', '')).strip()
        d = str(item.get('dir', '')).strip()
        if not pid or not path:
            continue
        out.append({'id': pid, 'name': name or pid, 'path': path, 'dir': d})
    return out


PREVIEW_PRESETS: list[dict[str, str]] = _load_preview_presets()

_events: deque[dict[str, Any]] = deque(maxlen=80)
_broadcaster: Callable[[dict[str, Any]], Any] | None = None
_event_seq = 0


def set_broadcaster(fn: Callable[[dict[str, Any]], Any] | None) -> None:
    global _broadcaster
    _broadcaster = fn


async def push_event(
    kind: str,
    title: str,
    detail: str = '',
    task_id: str = '',
    level: str = 'info',
) -> dict[str, Any]:
    global _event_seq
    _event_seq += 1
    ev = {
        'id': _event_seq,
        'ts': time.time(),
        'kind': str(kind)[:40],
        'title': str(title)[:200],
        'detail': str(detail)[:500],
        'task_id': str(task_id)[:80],
        'level': str(level)[:16],
    }
    _events.append(ev)
    if _broadcaster is not None:
        try:
            res = _broadcaster({'type': 'watch_event', 'event': ev})
            if asyncio.iscoroutine(res):
                await res
        except Exception:
            pass
    return ev


def list_events(limit: int = 40) -> list[dict[str, Any]]:
    limit = max(1, min(int(limit), 80))
    return list(_events)[-limit:]


def _safe_repo_dir(repo_name: str) -> Path | None:
    if not isinstance(repo_name, str) or not REPO_NAME_RE.match(repo_name):
        return None
    if repo_name in ('.', '..') or '..' in repo_name:
        return None
    try:
        p = (PROJECTS_ROOT / repo_name).resolve()
    except Exception:
        return None
    if PROJECTS_ROOT not in p.parents:
        return None
    if not (p / '.git').exists():
        return None
    return p


def _git_mtime(repo: Path) -> float:
    best = 0.0
    for rel in ('.git/index', '.git/HEAD'):
        try:
            st = (repo / rel).stat()
            if st.st_mtime > best:
                best = st.st_mtime
        except Exception:
            continue
    return best


def list_projects(limit: int = 25) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    try:
        children = list(PROJECTS_ROOT.iterdir())
    except Exception:
        return out
    for child in children:
        try:
            if not child.is_dir() or not (child / '.git').exists():
                continue
            out.append({'name': child.name, 'mtime': _git_mtime(child)})
        except Exception:
            continue
    out.sort(key=lambda d: d['mtime'], reverse=True)
    return out[: max(1, min(int(limit), 200))]


_wake_lock = asyncio.Lock()
_last_wake_ts: float = -10.0
_mjpeg_clients: int = 0
_MAX_MJPEG_CLIENTS: int = 8
_tok_cache: tuple[float, str] = (0.0, '')


def _read_desktop_token() -> str:
    global _tok_cache
    env_tok = os.environ.get('LIVE_TALK_DESKTOP_TOKEN', '').strip()
    if env_tok:
        return env_tok
    try:
        st = DESKTOP_TOKEN_PATH.stat()
        if st.st_mtime == _tok_cache[0] and _tok_cache[1]:
            return _tok_cache[1]
        tok = DESKTOP_TOKEN_PATH.read_text(encoding='utf-8').strip()
        _tok_cache = (st.st_mtime, tok)
        return tok
    except Exception:
        return ''


def _kill_proc_group(proc: subprocess.Popen[Any]) -> None:
    try:
        os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
    except Exception:
        try:
            proc.kill()
        except Exception:
            pass


def _run_bounded(cmd: list[str], timeout: float = 4.0) -> tuple[int, str, str]:
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
        text=True,
        errors='replace',
    )
    try:
        out, err = proc.communicate(timeout=timeout)
        return proc.returncode, out or '', err or ''
    except subprocess.TimeoutExpired:
        _kill_proc_group(proc)
        try:
            out, err = proc.communicate(timeout=1.0)
        except Exception:
            out, err = '', ''
        return -9, out or '', err or ''


def _run_bounded_capped(
    cmd: list[str],
    timeout: float = 4.0,
    max_bytes: int = 262144,
) -> tuple[int, str, bool]:
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    timed_out = False

    def _on_timeout() -> None:
        nonlocal timed_out
        timed_out = True
        _kill_proc_group(proc)

    timer = threading.Timer(timeout, _on_timeout)
    timer.daemon = True
    timer.start()
    chunks: list[bytes] = []
    total = 0
    capped = False
    try:
        assert proc.stdout is not None
        while True:
            chunk = proc.stdout.read(16384)
            if not chunk:
                break
            rem = max_bytes - total
            if len(chunk) > rem:
                if rem > 0:
                    chunks.append(chunk[:rem])
                    total += rem
                capped = True
                _kill_proc_group(proc)
                break
            chunks.append(chunk)
            total += len(chunk)
    finally:
        timer.cancel()
        try:
            if proc.stdout is not None:
                proc.stdout.close()
        except Exception:
            pass
        try:
            proc.wait(timeout=1.0)
        except Exception:
            _kill_proc_group(proc)
            try:
                proc.wait(timeout=0.5)
            except Exception:
                pass
    rc = -9 if timed_out else (0 if capped else (proc.returncode if proc.returncode is not None else -1))
    return rc, b''.join(chunks).decode('utf-8', errors='replace'), capped


def _is_secret_path(path: str) -> bool:
    return bool(SECRET_FILE_RE.search(path.replace('\\', '/')))


def _strip_quotes(path: str) -> str:
    p = path.strip()
    if len(p) >= 2 and p[0] == '"' and p[-1] == '"':
        p = p[1:-1]
    return p


def _parse_diff_git_header(line: str) -> tuple[str, str] | None:
    rest = line[len('diff --git '):].strip()
    if not rest:
        return None
    if '"' not in rest:
        m = re.match(r'^a/(.+?) b/(.+?)$', rest)
        if m:
            return m.group(1), m.group(2)
    try:
        parts = shlex.split(rest)
    except ValueError:
        return None
    if len(parts) != 2:
        return None
    p1, p2 = parts[0], parts[1]
    if not (p1.startswith('a/') and p2.startswith('b/')):
        return None
    return p1[2:], p2[2:]


def _header_path_is_secret(line: str) -> bool:
    raw = line[4:].strip()
    if not raw or raw == '/dev/null':
        return False
    p = _strip_quotes(raw.split('\t', 1)[0].strip())
    if p.startswith('a/') or p.startswith('b/'):
        p = p[2:]
    return _is_secret_path(p)


def _filter_unified_diff(diff_text: str) -> str:
    if not diff_text:
        return ''
    kept: list[str] = []
    cur_block: list[str] = []
    keep_block = False
    in_header = False

    def _flush() -> None:
        if keep_block and cur_block:
            kept.extend(cur_block)
        cur_block.clear()

    for line in diff_text.splitlines(keepends=True):
        if line.startswith('diff --git '):
            _flush()
            in_header = True
            parsed = _parse_diff_git_header(line)
            if parsed is None:
                # Fail CLOSED whenever header cannot be parsed cleanly.
                keep_block = False
            else:
                p1, p2 = parsed
                keep_block = not (_is_secret_path(p1) or _is_secret_path(p2))
            if keep_block:
                cur_block.append(line)
            continue
        if keep_block:
            if line.startswith('@@ '):
                in_header = False
            elif in_header and (line.startswith('--- ') or line.startswith('+++ ')) and _header_path_is_secret(line):
                keep_block = False
                cur_block.clear()
                continue
            cur_block.append(line)
    _flush()
    return ''.join(kept)


def _expand_stat_paths(path_part: str) -> list[str]:
    p = _strip_quotes(path_part)
    # Handle git braced rename syntax: prefix{old => new}suffix
    m = re.match(r'^(.*?)\{(.*?) => (.*?)\}(.*)$', p)
    if m:
        pre, old_s, new_s, suf = m.groups()
        p1 = re.sub(r'/+', '/', (pre + old_s + suf).strip('/'))
        p2 = re.sub(r'/+', '/', (pre + new_s + suf).strip('/'))
        return [p1, p2]
    if ' => ' in p:
        s1, s2 = p.split(' => ', 1)
        return [_strip_quotes(s1), _strip_quotes(s2)]
    return [p]


def _filter_diff_stat(stat_text: str) -> str:
    if not stat_text:
        return ''
    kept_files: list[str] = []
    summary_lines: list[str] = []
    dropped_any = False
    for line in stat_text.splitlines():
        if not line.strip():
            continue
        if '|' in line:
            path_part = line.split('|', 1)[0].strip()
            candidates = _expand_stat_paths(path_part)
            if any(_is_secret_path(c) for c in candidates):
                dropped_any = True
                continue
            kept_files.append(line)
        else:
            # Also screen non-'|' lines (e.g. truncated mid-line at byte cap) for secrets
            if _is_secret_path(line) or '=>' in line:
                dropped_any = True
                continue
            summary_lines.append(line)
    if not kept_files:
        return ''
    if dropped_any:
        return '\n'.join(kept_files)
    return '\n'.join(kept_files + summary_lines)


def _git_cmd(repo: Path, *args: str) -> list[str]:
    return [
        'git',
        '-c', 'core.quotepath=false',
        '-c', 'diff.noprefix=false',
        '-c', 'diff.mnemonicPrefix=false',
        '-C', str(repo),
        *args,
    ]


async def get_repo_diff(repo_name: str) -> dict[str, Any]:
    repo = _safe_repo_dir(repo_name)
    if repo is None:
        raise HTTPException(status_code=400, detail='invalid repo name')
    if not repo.exists():
        raise HTTPException(status_code=404, detail='repo not found')

    def _work() -> dict[str, Any]:
        rc, out, _ = _run_bounded(_git_cmd(repo, 'rev-parse', '--abbrev-ref', 'HEAD'))
        branch = out.strip() if rc == 0 and out.strip() else 'unknown'

        rc, out, _ = _run_bounded_capped(_git_cmd(repo, 'status', '--porcelain=v1'), timeout=4.0, max_bytes=131072)
        dirty: list[dict[str, str]] = []
        if rc == 0:
            for line in out.splitlines():
                if len(line) < 4:
                    continue
                code = line[:2].strip() or '?'
                raw_path = line[3:].strip()
                if ' -> ' in raw_path:
                    src_p, dst_p = raw_path.split(' -> ', 1)
                    src_p = _strip_quotes(src_p)
                    dst_p = _strip_quotes(dst_p)
                    if _is_secret_path(src_p) or _is_secret_path(dst_p):
                        continue
                    path = dst_p
                else:
                    path = _strip_quotes(raw_path)
                    if _is_secret_path(path):
                        continue
                if not path:
                    continue
                dirty.append({'path': path, 'code': code})

        rc, out, _ = _run_bounded(
            _git_cmd(repo, 'log', '-n', '5', '--pretty=format:%h%x09%cr%x09%s')
        )
        commits: list[dict[str, str]] = []
        if rc == 0:
            for line in out.splitlines():
                parts = line.split('\t', 2)
                if len(parts) == 3:
                    commits.append({'hash': parts[0], 'rel': parts[1], 'msg': parts[2]})

        rc, stat_out, stat_capped = _run_bounded_capped(
            _git_cmd(repo, 'diff', '--no-color', '--no-ext-diff', '--stat=1000'),
            timeout=4.0,
            max_bytes=65536,
        )
        rc2, raw_diff, diff_capped = _run_bounded_capped(
            _git_cmd(repo, 'diff', '--no-color', '--no-ext-diff'),
            timeout=5.0,
            max_bytes=262144,
        )
        filtered = _filter_unified_diff(raw_diff if rc2 == 0 else '')
        filtered_stat = _filter_diff_stat(stat_out if rc == 0 else '')
        combined = ''
        if filtered_stat.strip():
            combined += filtered_stat.strip() + '\n\n'
        combined += filtered
        truncated = stat_capped or diff_capped or len(combined) > 24000
        if len(combined) > 24000:
            combined = combined[:24000] + '\n... (truncated)'
        elif truncated and combined:
            combined += '\n... (truncated)'

        return {
            'ok': True,
            'repo': repo_name,
            'branch': branch,
            'dirty_files': dirty,
            'recent_commits': commits,
            'diff_text': combined,
            'truncated': truncated,
            'ts': time.time(),
        }

    return await asyncio.to_thread(_work)


def _newest_mtime(root: Path, max_depth: int = 2, max_entries: int = 120) -> float:
    best = 0.0
    seen = 0
    stack: list[tuple[Path, int]] = [(root, 0)]
    while stack and seen < max_entries:
        cur, depth = stack.pop()
        try:
            entries = list(cur.iterdir())
        except Exception:
            continue
        for entry in entries:
            if seen >= max_entries:
                break
            seen += 1
            try:
                st = entry.stat()
                if st.st_mtime > best:
                    best = st.st_mtime
                if entry.is_dir() and depth < max_depth and entry.name not in ('.git', 'node_modules'):
                    stack.append((entry, depth + 1))
            except Exception:
                continue
    return best


def preview_stamp(path: str) -> dict[str, Any]:
    if not isinstance(path, str) or not path or len(path) > 120:
        raise HTTPException(status_code=400, detail='invalid path')
    if not path.startswith('/') or path.startswith('//'):
        raise HTTPException(status_code=400, detail='invalid path')
    if '//' in path or '%' in path or '..' in path or '\\' in path:
        raise HTTPException(status_code=400, detail='invalid path')
    if not PREVIEW_PATH_RE.match(path):
        raise HTTPException(status_code=400, detail='invalid path')

    stamp = 0.0
    best_len = -1
    for preset in PREVIEW_PRESETS:
        pp = preset.get('path', '')
        if not pp:
            continue
        if pp == '/':
            matched = path == '/'
        else:
            matched = path == pp or path.startswith(pp)
        if matched and len(pp) > best_len:
            best_len = len(pp)
            d = preset.get('dir', '')
            if d:
                try:
                    root = Path(d).resolve()
                    if root.is_dir():
                        stamp = _newest_mtime(root)
                except Exception:
                    stamp = 0.0
    return {'ok': True, 'path': path, 'stamp': stamp}


def _auth_headers() -> dict[str, str]:
    tok = _read_desktop_token()
    return {'Authorization': f'Bearer {tok}'} if tok else {}


async def _desktop_status() -> dict[str, Any]:
    try:
        async with httpx.AsyncClient(timeout=1.5) as client:
            r = await client.get(f'{DESKTOP_BASE}/health', headers=_auth_headers())
        if r.status_code in (401, 403):
            print('WARNING: Desktop screen agent auth mismatch on /health (401/403)', flush=True)
            return {'online': False, 'error': 'Desktop screen agent auth mismatch'}
        if r.status_code != 200:
            return {'online': False, 'error': 'Desktop offline or screen agent stopped'}
        try:
            data = r.json()
        except Exception:
            data = {}
        if not isinstance(data, dict):
            data = {}
        out = {'online': True}
        out.update(data)
        return out
    except Exception:
        return {'online': False, 'error': 'Desktop offline or screen agent stopped'}


def _clamp(v: int, lo: int, hi: int) -> int:
    try:
        v = int(v)
    except Exception:
        v = lo
    return max(lo, min(hi, v))


def register(app: Any, *, broadcast_fn: Callable[[dict[str, Any]], Any] | None = None) -> None:
    set_broadcaster(broadcast_fn)

    @app.get('/api/watch/projects')
    async def watch_projects() -> dict[str, Any]:
        projects = await asyncio.to_thread(list_projects)
        presets = [{'id': p['id'], 'name': p['name'], 'path': p['path']} for p in PREVIEW_PRESETS]
        return {'projects': projects, 'presets': presets}

    @app.get('/api/watch/diff')
    async def watch_diff(repo: str = '') -> dict[str, Any]:
        name = (repo or '').strip()
        if not name:
            projects = await asyncio.to_thread(list_projects, 1)
            if not projects:
                raise HTTPException(status_code=404, detail='no projects found')
            name = projects[0]['name']
        return await get_repo_diff(name)

    @app.get('/api/watch/activity')
    async def watch_activity() -> dict[str, Any]:
        return {'events': list_events(40)}

    @app.get('/api/watch/preview-stamp')
    async def watch_preview_stamp(path: str = '/today/') -> dict[str, Any]:
        return await asyncio.to_thread(preview_stamp, path)

    @app.get('/api/watch/desktop/status')
    async def desktop_status() -> dict[str, Any]:
        return await _desktop_status()

    @app.get('/api/watch/desktop/frame')
    async def desktop_frame(monitor: int = 0, max_w: int = 1280, q: int = 68) -> Response:
        monitor = _clamp(monitor, 0, 4)
        max_w = _clamp(max_w, 480, 1920)
        q = _clamp(q, 40, 90)
        url = f'{DESKTOP_BASE}/frame?monitor={monitor}&max_w={max_w}&q={q}'
        try:
            async with httpx.AsyncClient(timeout=4.0) as client:
                r = await client.get(url, headers=_auth_headers())
            if r.status_code in (401, 403):
                print('WARNING: Desktop screen agent auth mismatch (401/403)', flush=True)
                return JSONResponse(
                    status_code=503,
                    content={'ok': False, 'error': 'Desktop screen agent auth mismatch'},
                )
            if r.status_code != 200:
                return JSONResponse(
                    status_code=503,
                    content={'ok': False, 'error': 'Desktop offline or screen agent stopped'},
                )
            ctype = (r.headers.get('content-type') or '').lower()
            if 'image/jpeg' not in ctype or not r.content:
                return JSONResponse(
                    status_code=503,
                    content={'ok': False, 'error': 'Desktop offline or screen agent stopped'},
                )
            return Response(
                content=r.content,
                media_type='image/jpeg',
                headers={'Cache-Control': 'no-store'},
            )
        except Exception:
            return JSONResponse(
                status_code=503,
                content={'ok': False, 'error': 'Desktop offline or screen agent stopped'},
            )

    @app.get('/api/watch/desktop/mjpeg')
    async def desktop_mjpeg(
        request: Request,
        monitor: int = 0,
        fps: int = 3,
        max_w: int = 1024,
        q: int = 62,
    ) -> Response:
        global _mjpeg_clients
        if _mjpeg_clients >= _MAX_MJPEG_CLIENTS:
            return JSONResponse(
                status_code=503,
                content={'ok': False, 'error': 'Too many active Desktop stream viewers'},
            )
        _mjpeg_clients += 1
        monitor = _clamp(monitor, 0, 4)
        fps = _clamp(fps, 1, 5)
        max_w = _clamp(max_w, 480, 1600)
        q = _clamp(q, 40, 85)
        frame_url = f'{DESKTOP_BASE}/frame?monitor={monitor}&max_w={max_w}&q={q}'
        interval = 1.0 / float(fps)
        timeout = httpx.Timeout(connect=3.0, read=5.0, write=5.0, pool=5.0)
        client = httpx.AsyncClient(timeout=timeout)
        closed = False
        released = False
        close_task: asyncio.Task[Any] | None = None

        async def _cleanup() -> None:
            global _mjpeg_clients
            nonlocal closed, released, close_task
            if not released:
                released = True
                _mjpeg_clients = max(0, _mjpeg_clients - 1)
            if closed:
                return
            if close_task is None:
                close_task = asyncio.create_task(client.aclose())
            try:
                await asyncio.shield(close_task)
                closed = True
            except asyncio.CancelledError:
                raise
            except Exception:
                closed = True

        async def _fetch_frame() -> tuple[int, bytes, str]:
            r = await client.get(frame_url, headers=_auth_headers())
            ctype = (r.headers.get('content-type') or '').lower()
            return r.status_code, r.content, ctype

        # Fetch first frame synchronously; close and release slot on error or cancellation.
        try:
            code, first_jpg, ctype = await _fetch_frame()
        except asyncio.CancelledError:
            await _cleanup()
            raise
        except Exception:
            await _cleanup()
            return JSONResponse(
                status_code=503,
                content={'ok': False, 'error': 'Desktop offline or screen agent stopped'},
            )
        if code in (401, 403):
            print('WARNING: Desktop screen agent auth mismatch on /mjpeg (401/403)', flush=True)
            await _cleanup()
            return JSONResponse(
                status_code=503,
                content={'ok': False, 'error': 'Desktop screen agent auth mismatch'},
            )
        if code != 200 or 'image/jpeg' not in ctype or not first_jpg:
            await _cleanup()
            return JSONResponse(
                status_code=503,
                content={'ok': False, 'error': 'Desktop offline or screen agent stopped'},
            )

        def _pack(jpg: bytes) -> bytes:
            hdr = (
                f'--frame\r\n'
                f'Content-Type: image/jpeg\r\n'
                f'Content-Length: {len(jpg)}\r\n\r\n'
            ).encode('ascii')
            return hdr + jpg + b'\r\n'

        async def _gen():
            misses = 0
            try:
                yield _pack(first_jpg)
                while True:
                    if await request.is_disconnected():
                        break
                    t0 = time.monotonic()
                    try:
                        sc, jpg, ct = await _fetch_frame()
                        if sc == 200 and 'image/jpeg' in ct and jpg:
                            misses = 0
                            yield _pack(jpg)
                        else:
                            misses += 1
                            if misses >= 4:
                                break
                            await asyncio.sleep(0.4)
                            continue
                    except asyncio.CancelledError:
                        raise
                    except Exception:
                        misses += 1
                        if misses >= 4:
                            break
                        await asyncio.sleep(0.4)
                        continue
                    wait_s = max(0.04, interval - (time.monotonic() - t0))
                    await asyncio.sleep(wait_s)
            except asyncio.CancelledError:
                raise
            finally:
                await _cleanup()

        return StreamingResponse(
            _gen(),
            media_type='multipart/x-mixed-replace; boundary=frame',
            headers={'Cache-Control': 'no-store'},
            background=BackgroundTask(_cleanup),
        )

    @app.post('/api/watch/desktop/wake-agent')
    async def desktop_wake_agent() -> dict[str, Any]:
        global _last_wake_ts

        wake_cmd_raw = os.environ.get('LIVE_TALK_DESKTOP_WAKE_CMD', '').strip()
        if not wake_cmd_raw:
            return JSONResponse(
                status_code=501,
                content={'ok': False, 'error': 'LIVE_TALK_DESKTOP_WAKE_CMD not configured'},
            )
        try:
            wake_cmd = shlex.split(wake_cmd_raw)
        except ValueError:
            return JSONResponse(
                status_code=501,
                content={'ok': False, 'error': 'LIVE_TALK_DESKTOP_WAKE_CMD not configured'},
            )
        if not wake_cmd:
            return JSONResponse(
                status_code=501,
                content={'ok': False, 'error': 'LIVE_TALK_DESKTOP_WAKE_CMD not configured'},
            )

        def _wake() -> int:
            rc, _, _ = _run_bounded(wake_cmd, timeout=8.0)
            return rc

        async with _wake_lock:
            now = time.monotonic()
            if now - _last_wake_ts < 5.0:
                return await _desktop_status()
            _last_wake_ts = now
            rc = await asyncio.to_thread(_wake)
            await asyncio.sleep(1.5)
            status = await _desktop_status()
            if rc != 0 and not status.get('online'):
                status = dict(status)
                status['error'] = 'Wake command failed and Desktop is still offline'
            return status