import json
import sqlite3
import threading
import time
import uuid
from pathlib import Path
from typing import Any, Optional, Union

DEFAULT_DB_PATH = Path(__file__).resolve().parent.parent / "data" / "livetalk.db"


class Store:
    def __init__(self, db_path: Optional[Union[str, Path]] = None) -> None:
        self._lock = threading.Lock()
        path = DEFAULT_DB_PATH if db_path is None else Path(db_path)
        self._is_memory = str(path) == ":memory:"
        if not self._is_memory:
            path.parent.mkdir(parents=True, exist_ok=True)
        self._path = str(path)
        self._conn = sqlite3.connect(self._path, check_same_thread=False)
        self._conn.row_factory = sqlite3.Row
        self._init_db()

    def _init_db(self) -> None:
        with self._lock:
            cur = self._conn.cursor()
            if not self._is_memory:
                cur.execute("PRAGMA journal_mode=WAL")
            cur.execute("PRAGMA synchronous=NORMAL")
            cur.execute("PRAGMA busy_timeout=5000")
            cur.execute(
                """
                CREATE TABLE IF NOT EXISTS messages (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    ts REAL NOT NULL,
                    char_id TEXT NOT NULL,
                    role TEXT NOT NULL,
                    content TEXT NOT NULL,
                    has_vision INTEGER NOT NULL DEFAULT 0,
                    meta_json TEXT NOT NULL DEFAULT '{}'
                )
                """
            )
            cur.execute(
                "CREATE INDEX IF NOT EXISTS idx_messages_char_id_id ON messages (char_id, id)"
            )
            cur.execute(
                """
                CREATE TABLE IF NOT EXISTS pending_actions (
                    id TEXT PRIMARY KEY,
                    ts REAL NOT NULL,
                    updated_ts REAL NOT NULL,
                    char_id TEXT NOT NULL,
                    tool_name TEXT NOT NULL,
                    args_json TEXT NOT NULL,
                    summary TEXT NOT NULL,
                    status TEXT NOT NULL DEFAULT 'pending',
                    result_text TEXT NOT NULL DEFAULT ''
                )
                """
            )
            cur.execute(
                "CREATE INDEX IF NOT EXISTS idx_pending_actions_status_ts ON pending_actions (status, ts)"
            )
            cur.execute(
                """
                CREATE TABLE IF NOT EXISTS bg_tasks (
                    id TEXT PRIMARY KEY,
                    ts REAL NOT NULL,
                    updated_ts REAL NOT NULL,
                    title TEXT NOT NULL,
                    prompt TEXT NOT NULL,
                    status TEXT NOT NULL DEFAULT 'running',
                    summary TEXT NOT NULL DEFAULT '',
                    output_text TEXT NOT NULL DEFAULT ''
                )
                """
            )
            cur.execute("CREATE INDEX IF NOT EXISTS idx_bg_tasks_ts ON bg_tasks (ts)")
            cur.execute(
                """
                CREATE TABLE IF NOT EXISTS desktop_skills (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    app_key TEXT NOT NULL,
                    note TEXT NOT NULL,
                    updated_ts REAL NOT NULL,
                    UNIQUE(app_key, note)
                )
                """
            )
            cur.execute(
                "CREATE INDEX IF NOT EXISTS idx_desktop_skills_app_ts ON desktop_skills (app_key, updated_ts)"
            )
            self._conn.commit()

    @staticmethod
    def _row_to_message(row: sqlite3.Row) -> dict:
        try:
            meta = json.loads(row["meta_json"]) if row["meta_json"] else {}
        except (ValueError, TypeError):
            meta = {}
        return {
            "id": row["id"],
            "ts": row["ts"],
            "char_id": row["char_id"],
            "role": row["role"],
            "content": row["content"],
            "has_vision": bool(row["has_vision"]),
            "meta": meta,
        }

    @staticmethod
    def _row_to_action(row: sqlite3.Row) -> dict:
        try:
            args = json.loads(row["args_json"]) if row["args_json"] else {}
        except (ValueError, TypeError):
            args = {}
        return {
            "id": row["id"],
            "ts": row["ts"],
            "updated_ts": row["updated_ts"],
            "char_id": row["char_id"],
            "tool_name": row["tool_name"],
            "args": args,
            "summary": row["summary"],
            "status": row["status"],
            "result_text": row["result_text"],
        }

    @staticmethod
    def _row_to_task(row: sqlite3.Row) -> dict:
        return {
            "id": row["id"],
            "ts": row["ts"],
            "updated_ts": row["updated_ts"],
            "title": row["title"],
            "prompt": row["prompt"],
            "status": row["status"],
            "summary": row["summary"],
            "output_text": row["output_text"],
        }

    def add_message(
        self,
        char_id: str,
        role: str,
        content: str,
        has_vision: bool = False,
        meta: Optional[dict] = None,
    ) -> dict:
        ts = time.time()
        meta_json = json.dumps(meta or {}, ensure_ascii=False)
        with self._lock:
            cur = self._conn.cursor()
            cur.execute(
                "INSERT INTO messages (ts, char_id, role, content, has_vision, meta_json) "
                "VALUES (?, ?, ?, ?, ?, ?)",
                (ts, char_id, role, content, 1 if has_vision else 0, meta_json),
            )
            msg_id = cur.lastrowid
            self._conn.commit()
        return {
            "id": msg_id,
            "ts": ts,
            "char_id": char_id,
            "role": role,
            "content": content,
            "has_vision": bool(has_vision),
            "meta": meta or {},
        }

    def get_history(self, char_id: str, limit: int = 30) -> list:
        with self._lock:
            cur = self._conn.cursor()
            cur.execute(
                "SELECT * FROM messages WHERE char_id = ? ORDER BY id DESC LIMIT ?",
                (char_id, limit),
            )
            rows = cur.fetchall()
        return [self._row_to_message(r) for r in reversed(rows)]

    def clear_history(self, char_id: Optional[str] = None) -> None:
        with self._lock:
            cur = self._conn.cursor()
            if char_id is None:
                cur.execute("DELETE FROM messages")
            else:
                cur.execute("DELETE FROM messages WHERE char_id = ?", (char_id,))
            self._conn.commit()

    def create_action(
        self, char_id: str, tool_name: str, args: dict, summary: str
    ) -> dict:
        action_id = uuid.uuid4().hex[:12]
        ts = time.time()
        args_json = json.dumps(args or {}, ensure_ascii=False)
        with self._lock:
            cur = self._conn.cursor()
            cur.execute(
                "INSERT INTO pending_actions "
                "(id, ts, updated_ts, char_id, tool_name, args_json, summary, status, result_text) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, 'pending', '')",
                (action_id, ts, ts, char_id, tool_name, args_json, summary),
            )
            self._conn.commit()
        return {
            "id": action_id,
            "ts": ts,
            "updated_ts": ts,
            "char_id": char_id,
            "tool_name": tool_name,
            "args": args or {},
            "summary": summary,
            "status": "pending",
            "result_text": "",
        }

    def get_action(self, action_id: str) -> Optional[dict]:
        with self._lock:
            cur = self._conn.cursor()
            cur.execute("SELECT * FROM pending_actions WHERE id = ?", (action_id,))
            row = cur.fetchone()
        return self._row_to_action(row) if row else None

    def latest_pending_action(self, char_id: Optional[str] = None) -> Optional[dict]:
        with self._lock:
            cur = self._conn.cursor()
            if char_id is None:
                cur.execute(
                    "SELECT * FROM pending_actions WHERE status = 'pending' "
                    "ORDER BY ts DESC LIMIT 1"
                )
            else:
                cur.execute(
                    "SELECT * FROM pending_actions WHERE status = 'pending' AND char_id = ? "
                    "ORDER BY ts DESC LIMIT 1",
                    (char_id,),
                )
            row = cur.fetchone()
        return self._row_to_action(row) if row else None

    def list_actions(self, limit: int = 20, char_id: Optional[str] = None) -> list:
        with self._lock:
            cur = self._conn.cursor()
            if char_id is None:
                cur.execute(
                    "SELECT * FROM pending_actions ORDER BY ts DESC LIMIT ?", (limit,)
                )
            else:
                cur.execute(
                    "SELECT * FROM pending_actions WHERE char_id = ? ORDER BY ts DESC LIMIT ?",
                    (char_id, limit),
                )
            rows = cur.fetchall()
        return [self._row_to_action(r) for r in rows]

    def claim_pending_action(self, action_id: str) -> Optional[dict]:
        """Atomically transition pending -> executing (prevents TOCTOU double-execution)."""
        updated_ts = time.time()
        with self._lock:
            cur = self._conn.cursor()
            cur.execute(
                "UPDATE pending_actions SET status = 'executing', updated_ts = ? "
                "WHERE id = ? AND status = 'pending'",
                (updated_ts, action_id),
            )
            self._conn.commit()
            if cur.rowcount != 1:
                return None
            cur.execute("SELECT * FROM pending_actions WHERE id = ?", (action_id,))
            row = cur.fetchone()
        return self._row_to_action(row) if row else None

    def reject_pending_action(
        self, action_id: str, result_text: str = "Cancelled by owner."
    ) -> Optional[dict]:
        """Atomically transition pending -> rejected."""
        updated_ts = time.time()
        with self._lock:
            cur = self._conn.cursor()
            cur.execute(
                "UPDATE pending_actions SET status = 'rejected', result_text = ?, updated_ts = ? "
                "WHERE id = ? AND status = 'pending'",
                (result_text, updated_ts, action_id),
            )
            self._conn.commit()
            if cur.rowcount != 1:
                return None
            cur.execute("SELECT * FROM pending_actions WHERE id = ?", (action_id,))
            row = cur.fetchone()
        return self._row_to_action(row) if row else None

    def cancel_pending_actions(
        self, char_id: Optional[str] = None, reason: str = "Cancelled on conversation reset."
    ) -> int:
        """Reject all pending actions for a character (or all characters) on reset."""
        updated_ts = time.time()
        with self._lock:
            cur = self._conn.cursor()
            if char_id is None:
                cur.execute(
                    "UPDATE pending_actions SET status = 'rejected', result_text = ?, updated_ts = ? "
                    "WHERE status = 'pending'",
                    (reason, updated_ts),
                )
            else:
                cur.execute(
                    "UPDATE pending_actions SET status = 'rejected', result_text = ?, updated_ts = ? "
                    "WHERE status = 'pending' AND char_id = ?",
                    (reason, updated_ts, char_id),
                )
            self._conn.commit()
            return cur.rowcount

    def mark_stale_interrupted(self) -> None:
        """Mark leftover executing/running rows from a prior crash as interrupted."""
        updated_ts = time.time()
        with self._lock:
            cur = self._conn.cursor()
            cur.execute(
                "UPDATE pending_actions SET status = 'error', result_text = 'Interrupted by server restart.', updated_ts = ? "
                "WHERE status = 'executing'",
                (updated_ts,),
            )
            cur.execute(
                "UPDATE bg_tasks SET status = 'error', summary = 'Interrupted by server restart.', updated_ts = ? "
                "WHERE status = 'running'",
                (updated_ts,),
            )
            self._conn.commit()

    def update_action(
        self, action_id: str, status: str, result_text: str = ""
    ) -> Optional[dict]:
        updated_ts = time.time()
        with self._lock:
            cur = self._conn.cursor()
            cur.execute(
                "UPDATE pending_actions SET status = ?, result_text = ?, updated_ts = ? "
                "WHERE id = ?",
                (status, result_text, updated_ts, action_id),
            )
            self._conn.commit()
            if cur.rowcount == 0:
                return None
            cur.execute("SELECT * FROM pending_actions WHERE id = ?", (action_id,))
            row = cur.fetchone()
        return self._row_to_action(row) if row else None

    def create_task(
        self,
        title: str,
        prompt: str,
        status: str = "running",
        summary: str = "",
    ) -> dict:
        task_id = uuid.uuid4().hex[:12]
        ts = time.time()
        with self._lock:
            cur = self._conn.cursor()
            cur.execute(
                "INSERT INTO bg_tasks "
                "(id, ts, updated_ts, title, prompt, status, summary, output_text) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, '')",
                (task_id, ts, ts, title, prompt, status, summary),
            )
            self._conn.commit()
        return {
            "id": task_id,
            "ts": ts,
            "updated_ts": ts,
            "title": title,
            "prompt": prompt,
            "status": status,
            "summary": summary,
            "output_text": "",
        }

    def get_task(self, task_id: str) -> Optional[dict]:
        with self._lock:
            cur = self._conn.cursor()
            cur.execute("SELECT * FROM bg_tasks WHERE id = ?", (task_id,))
            row = cur.fetchone()
        return self._row_to_task(row) if row else None

    def update_task(
        self,
        task_id: str,
        status: str,
        summary: Optional[str] = None,
        output_text: Optional[str] = None,
    ) -> Optional[dict]:
        updated_ts = time.time()
        with self._lock:
            cur = self._conn.cursor()
            cur.execute("SELECT * FROM bg_tasks WHERE id = ?", (task_id,))
            row = cur.fetchone()
            if row is None:
                return None
            new_summary = row["summary"] if summary is None else summary
            new_output = row["output_text"] if output_text is None else output_text
            cur.execute(
                "UPDATE bg_tasks SET status = ?, summary = ?, output_text = ?, updated_ts = ? "
                "WHERE id = ?",
                (status, new_summary, new_output, updated_ts, task_id),
            )
            self._conn.commit()
            cur.execute("SELECT * FROM bg_tasks WHERE id = ?", (task_id,))
            row = cur.fetchone()
        return self._row_to_task(row) if row else None

    def list_tasks(self, limit: int = 15) -> list:
        with self._lock:
            cur = self._conn.cursor()
            cur.execute("SELECT * FROM bg_tasks ORDER BY ts DESC LIMIT ?", (limit,))
            rows = cur.fetchall()
        return [self._row_to_task(r) for r in rows]

    def save_desktop_skill(self, app_key: str, note: str, max_per_app: int = 10) -> dict:
        key = "".join(c for c in str(app_key or "").strip().lower() if c.isalnum() or c in "-_")[:40]
        clean_note = " ".join(str(note or "").split()).strip()[:240]
        if not key or not clean_note:
            raise ValueError("app_key and note are required")
        now = time.time()
        with self._lock:
            cur = self._conn.cursor()
            cur.execute(
                "INSERT INTO desktop_skills (app_key, note, updated_ts) VALUES (?, ?, ?) "
                "ON CONFLICT(app_key, note) DO UPDATE SET updated_ts = excluded.updated_ts",
                (key, clean_note, now),
            )
            cur.execute(
                "DELETE FROM desktop_skills WHERE app_key = ? AND id NOT IN ("
                "SELECT id FROM desktop_skills WHERE app_key = ? ORDER BY updated_ts DESC, id DESC LIMIT ?)",
                (key, key, max_per_app),
            )
            self._conn.commit()
        return {"app_key": key, "note": clean_note, "updated_ts": now}

    def get_desktop_skills(self, app_key: str, limit: int = 8) -> list[str]:
        key = "".join(c for c in str(app_key or "").strip().lower() if c.isalnum() or c in "-_")[:40]
        if not key:
            return []
        with self._lock:
            cur = self._conn.cursor()
            cur.execute(
                "SELECT note FROM desktop_skills WHERE app_key = ? ORDER BY updated_ts DESC LIMIT ?",
                (key, limit),
            )
            rows = cur.fetchall()
        return [str(r["note"]) for r in rows]

    def list_desktop_skills(self, limit: int = 30) -> list[dict]:
        with self._lock:
            cur = self._conn.cursor()
            cur.execute(
                "SELECT app_key, note, updated_ts FROM desktop_skills ORDER BY updated_ts DESC LIMIT ?",
                (limit,),
            )
            rows = cur.fetchall()
        return [{"app_key": r["app_key"], "note": r["note"], "updated_ts": r["updated_ts"]} for r in rows]

    def close(self) -> None:
        with self._lock:
            try:
                self._conn.close()
            except Exception:
                pass


_store: Optional[Store] = None
_store_lock = threading.Lock()


def get_store() -> Store:
    global _store
    if _store is None:
        with _store_lock:
            if _store is None:
                _store = Store()
    return _store