"""SQLite persistence for conversations, tasks, retained images and asset references.

All access happens on the event-loop thread (queries are tiny), which also makes
check-then-insert sequences atomic with respect to other requests.
"""
from __future__ import annotations

import json
import sqlite3
from pathlib import Path

SCHEMA = """
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS conversations (
    conversation_id TEXT PRIMARY KEY,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    had_images INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS tasks (
    task_id TEXT PRIMARY KEY,
    client_task_id TEXT NOT NULL UNIQUE,
    conversation_id TEXT NOT NULL,
    seq INTEGER NOT NULL UNIQUE,
    status TEXT NOT NULL,
    created_at TEXT NOT NULL,
    created_ts REAL NOT NULL,
    started_at TEXT,
    finished_at TEXT,
    request_text TEXT,
    image_count INTEGER NOT NULL,
    error_json TEXT,
    answer_json TEXT,
    phone_received_at TEXT,
    watch_received_at TEXT
);
CREATE INDEX IF NOT EXISTS tasks_conversation ON tasks (conversation_id, created_ts);
CREATE INDEX IF NOT EXISTS tasks_status ON tasks (status);
CREATE TABLE IF NOT EXISTS images (
    task_id TEXT NOT NULL,
    idx INTEGER NOT NULL,
    path TEXT NOT NULL,
    bytes INTEGER NOT NULL,
    created_ts REAL NOT NULL,
    expired INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (task_id, idx)
);
CREATE TABLE IF NOT EXISTS task_assets (
    task_id TEXT NOT NULL,
    asset_id TEXT NOT NULL,
    PRIMARY KEY (task_id, asset_id)
);
CREATE INDEX IF NOT EXISTS task_assets_asset ON task_assets (asset_id);
"""

TERMINAL = ("completed", "failed")


class Store:
    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.db = sqlite3.connect(str(path), isolation_level=None, check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA synchronous=NORMAL")
        self.db.executescript(SCHEMA)
        row = self.db.execute("SELECT value FROM meta WHERE key='last_seq'").fetchone()
        top = self.db.execute("SELECT COALESCE(MAX(seq), 0) FROM tasks").fetchone()[0]
        self.last_seq = max(int(row["value"]) if row else 0, int(top))
        mark = self.db.execute("SELECT value FROM meta WHERE key='history_mark'").fetchone()
        self.history_mark = int(mark["value"]) if mark else 0

    def close(self) -> None:
        self.db.close()

    # ------------------------------------------------------------ seq
    def _next_seq(self) -> int:
        self.last_seq += 1
        self.db.execute("INSERT INTO meta (key, value) VALUES ('last_seq', ?) "
                        "ON CONFLICT(key) DO UPDATE SET value=excluded.value", (str(self.last_seq),))
        return self.last_seq

    # ------------------------------------------------------------ conversations
    def ensure_conversation(self, conversation_id: str, now_iso: str) -> None:
        self.db.execute("INSERT OR IGNORE INTO conversations (conversation_id, created_at, updated_at) "
                        "VALUES (?, ?, ?)", (conversation_id, now_iso, now_iso))

    def touch_conversation(self, conversation_id: str, now_iso: str, had_images: bool = False) -> None:
        self.db.execute("UPDATE conversations SET updated_at=?, had_images=MAX(had_images, ?) "
                        "WHERE conversation_id=?", (now_iso, int(had_images), conversation_id))

    def conversation(self, conversation_id: str) -> sqlite3.Row | None:
        return self.db.execute("SELECT * FROM conversations WHERE conversation_id=?", (conversation_id,)).fetchone()

    def conversation_images_available(self, conversation_id: str) -> bool:
        conv = self.conversation(conversation_id)
        if conv is None or not conv["had_images"]:
            return True  # nothing has expired
        row = self.db.execute(
            "SELECT COUNT(*) FROM images i JOIN tasks t ON t.task_id=i.task_id "
            "WHERE t.conversation_id=? AND i.expired=0", (conversation_id,)).fetchone()
        return row[0] > 0

    # ------------------------------------------------------------ tasks
    def task_by_client_id(self, client_task_id: str) -> sqlite3.Row | None:
        return self.db.execute("SELECT * FROM tasks WHERE client_task_id=?", (client_task_id,)).fetchone()

    def task(self, task_id: str) -> sqlite3.Row | None:
        return self.db.execute("SELECT * FROM tasks WHERE task_id=?", (task_id,)).fetchone()

    def insert_task(self, *, task_id: str, client_task_id: str, conversation_id: str, now_iso: str,
                    now_ts: float, text: str | None, image_count: int) -> sqlite3.Row:
        self.db.execute("BEGIN IMMEDIATE")
        try:
            self.ensure_conversation(conversation_id, now_iso)
            self.touch_conversation(conversation_id, now_iso, had_images=image_count > 0)
            self.db.execute(
                "INSERT INTO tasks (task_id, client_task_id, conversation_id, seq, status, created_at, created_ts,"
                " request_text, image_count) VALUES (?, ?, ?, ?, 'queued', ?, ?, ?, ?)",
                (task_id, client_task_id, conversation_id, self._next_seq(), now_iso, now_ts, text, image_count))
            self.db.execute("COMMIT")
        except BaseException:
            self.db.execute("ROLLBACK")
            self.last_seq = self._reload_seq()
            raise
        return self.task(task_id)

    def _reload_seq(self) -> int:
        row = self.db.execute("SELECT value FROM meta WHERE key='last_seq'").fetchone()
        return int(row["value"]) if row else 0

    def update_task(self, task_id: str, **fields) -> sqlite3.Row:
        """Apply a state change and assign a new seq (every change is visible in the feed)."""
        cols = ", ".join(f"{k}=?" for k in fields)
        self.db.execute("BEGIN IMMEDIATE")
        try:
            seq = self._next_seq()
            self.db.execute(f"UPDATE tasks SET {cols}{', ' if cols else ''}seq=? WHERE task_id=?",
                            (*fields.values(), seq, task_id))
            self.db.execute("COMMIT")
        except BaseException:
            self.db.execute("ROLLBACK")
            self.last_seq = self._reload_seq()
            raise
        return self.task(task_id)

    def tasks_with_status(self, status: str) -> list[sqlite3.Row]:
        return self.db.execute("SELECT * FROM tasks WHERE status=? ORDER BY created_ts, seq", (status,)).fetchall()

    def active_count(self) -> int:
        return self.db.execute("SELECT COUNT(*) FROM tasks WHERE status IN ('queued','running')").fetchone()[0]

    def feed(self, since: int, limit: int) -> tuple[list[sqlite3.Row], bool]:
        if since <= 0:
            rows = self.db.execute("SELECT * FROM tasks ORDER BY seq DESC LIMIT ?", (limit,)).fetchall()
            return list(reversed(rows)), False
        rows = self.db.execute("SELECT * FROM tasks WHERE seq > ? ORDER BY seq ASC LIMIT ?",
                               (since, limit + 1)).fetchall()
        return rows[:limit], len(rows) > limit

    def max_seq(self) -> int:
        return self.db.execute("SELECT COALESCE(MAX(seq), 0) FROM tasks").fetchone()[0]

    def conversation_tasks(self, conversation_id: str) -> list[sqlite3.Row]:
        return self.db.execute("SELECT * FROM tasks WHERE conversation_id=? ORDER BY created_ts, seq",
                               (conversation_id,)).fetchall()

    def prior_tasks(self, conversation_id: str, before_ts: float, task_id: str) -> list[sqlite3.Row]:
        """Earlier tasks of a conversation, newest first."""
        return self.db.execute(
            "SELECT * FROM tasks WHERE conversation_id=? AND task_id<>? AND created_ts<=? "
            "ORDER BY created_ts DESC, seq DESC", (conversation_id, task_id, before_ts)).fetchall()

    # ------------------------------------------------------------ images
    def add_images(self, task_id: str, entries: list[tuple[int, str, int]], now_ts: float) -> None:
        self.db.executemany("INSERT INTO images (task_id, idx, path, bytes, created_ts) VALUES (?, ?, ?, ?, ?)",
                            [(task_id, idx, path, size, now_ts) for idx, path, size in entries])

    def task_images(self, task_id: str) -> list[sqlite3.Row]:
        return self.db.execute("SELECT * FROM images WHERE task_id=? ORDER BY idx", (task_id,)).fetchall()

    def images_older_than(self, ts: float) -> list[sqlite3.Row]:
        return self.db.execute("SELECT * FROM images WHERE expired=0 AND created_ts < ?", (ts,)).fetchall()

    def mark_image_expired(self, task_id: str, idx: int) -> None:
        self.db.execute("UPDATE images SET expired=1 WHERE task_id=? AND idx=?", (task_id, idx))

    # ------------------------------------------------------------ assets
    def set_task_assets(self, task_id: str, asset_ids: set[str]) -> None:
        self.db.executemany("INSERT OR IGNORE INTO task_assets (task_id, asset_id) VALUES (?, ?)",
                            [(task_id, a) for a in sorted(asset_ids)])

    def asset_referenced(self, asset_id: str) -> bool:
        return self.db.execute("SELECT 1 FROM task_assets WHERE asset_id=? LIMIT 1", (asset_id,)).fetchone() is not None

    def referenced_assets(self) -> set[str]:
        return {r[0] for r in self.db.execute("SELECT DISTINCT asset_id FROM task_assets")}

    # ------------------------------------------------------------ retention
    def expired_tasks(self, before_ts: float, keep: int) -> list[sqlite3.Row]:
        old = self.db.execute("SELECT * FROM tasks WHERE status IN ('completed','failed') AND created_ts < ?",
                              (before_ts,)).fetchall()
        extra = self.db.execute(
            "SELECT * FROM tasks WHERE status IN ('completed','failed') AND task_id NOT IN "
            "(SELECT task_id FROM tasks ORDER BY created_ts DESC LIMIT ?)", (keep,)).fetchall()
        seen, out = set(), []
        for r in [*old, *extra]:
            if r["task_id"] not in seen:
                seen.add(r["task_id"])
                out.append(r)
        return out

    def delete_task(self, task_id: str) -> None:
        self.db.execute("BEGIN IMMEDIATE")
        try:
            self.db.execute("DELETE FROM images WHERE task_id=?", (task_id,))
            self.db.execute("DELETE FROM task_assets WHERE task_id=?", (task_id,))
            self.db.execute("DELETE FROM tasks WHERE task_id=?", (task_id,))
            self.db.execute("COMMIT")
        except BaseException:
            self.db.execute("ROLLBACK")
            raise

    # ------------------------------------------------------------ clear history
    def clear_history(self) -> tuple[int, list[str]]:
        """Deletes every conversation, task, image row and asset reference in one transaction.

        The clear takes a seq of its own, so `last_seq` stays monotonic (clients' cursors stay
        valid) and the history mark strictly increases on every clear. Returns the new mark and
        the stored image paths, whose files the caller removes after the commit.
        """
        self.db.execute("BEGIN IMMEDIATE")
        try:
            paths = [r["path"] for r in self.db.execute("SELECT path FROM images")]
            self.db.execute("DELETE FROM images")
            self.db.execute("DELETE FROM task_assets")
            self.db.execute("DELETE FROM tasks")
            self.db.execute("DELETE FROM conversations")
            mark = self._next_seq()
            self.db.execute("INSERT INTO meta (key, value) VALUES ('history_mark', ?) "
                            "ON CONFLICT(key) DO UPDATE SET value=excluded.value", (str(mark),))
            self.db.execute("COMMIT")
        except BaseException:
            self.db.execute("ROLLBACK")
            self.last_seq = self._reload_seq()
            raise
        self.history_mark = mark
        return mark, paths

    def delete_empty_conversations(self) -> int:
        cur = self.db.execute("DELETE FROM conversations WHERE conversation_id NOT IN "
                              "(SELECT DISTINCT conversation_id FROM tasks)")
        return cur.rowcount


def row_to_task(row: sqlite3.Row) -> dict:
    """Contract Task JSON."""
    return {
        "task_id": row["task_id"],
        "client_task_id": row["client_task_id"],
        "conversation_id": row["conversation_id"],
        "seq": row["seq"],
        "status": row["status"],
        "created_at": row["created_at"],
        "started_at": row["started_at"],
        "finished_at": row["finished_at"],
        "request": {"text": row["request_text"], "image_count": row["image_count"]},
        "error": json.loads(row["error_json"]) if row["error_json"] else None,
        "answer": json.loads(row["answer_json"]) if row["answer_json"] else None,
        "delivery": {"phone_received_at": row["phone_received_at"], "watch_received_at": row["watch_received_at"]},
    }
