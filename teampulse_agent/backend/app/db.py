"""SQLite storage for the local TeamPulse backend."""

import os
import sqlite3
import threading
from contextlib import contextmanager

BASE_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA_DIR = os.environ.get("TEAMPULSE_DATA_DIR", os.path.join(BASE_DIR, "data"))
DB_PATH = os.path.join(DATA_DIR, "teampulse.db")
SCREENSHOT_DIR = os.path.join(DATA_DIR, "screenshots")

SCHEMA = """
CREATE TABLE IF NOT EXISTS users (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  email TEXT UNIQUE NOT NULL,
  name TEXT NOT NULL,
  password_hash TEXT NOT NULL,
  role TEXT NOT NULL DEFAULT 'employee',
  active INTEGER NOT NULL DEFAULT 1
);
CREATE TABLE IF NOT EXISTS tokens (
  token TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(id),
  device_id TEXT,
  created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS devices (
  id TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(id),
  info TEXT NOT NULL,
  created_at TEXT NOT NULL,
  last_seen_at TEXT
);
CREATE TABLE IF NOT EXISTS policies (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  body TEXT NOT NULL,
  created_at TEXT NOT NULL,
  active INTEGER NOT NULL DEFAULT 1
);
CREATE TABLE IF NOT EXISTS acknowledgements (
  user_id INTEGER NOT NULL REFERENCES users(id),
  policy_version_id TEXT NOT NULL,
  acknowledged_at TEXT NOT NULL,
  PRIMARY KEY (user_id, policy_version_id)
);
CREATE TABLE IF NOT EXISTS work_sessions (
  uuid TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(id),
  device_id TEXT,
  status TEXT NOT NULL,              -- working | on_break | closed
  started_at TEXT NOT NULL,
  ended_at TEXT,
  policy_version_id TEXT
);
CREATE TABLE IF NOT EXISTS batches (
  batch_uuid TEXT PRIMARY KEY,
  received_at TEXT NOT NULL,
  item_count INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS events (
  uuid TEXT PRIMARY KEY,
  batch_uuid TEXT NOT NULL,
  user_id INTEGER NOT NULL REFERENCES users(id),
  session_uuid TEXT,
  kind TEXT NOT NULL,                -- activity | break_start | break_end | clock_out
  payload TEXT NOT NULL,
  received_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_events_user_time ON events(user_id, received_at);
CREATE TABLE IF NOT EXISTS api_log (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  at TEXT NOT NULL,
  user_id INTEGER,
  method TEXT NOT NULL,
  path TEXT NOT NULL,
  status INTEGER,
  body TEXT
);
CREATE TABLE IF NOT EXISTS tasks (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  title TEXT NOT NULL,
  project TEXT,
  user_id INTEGER REFERENCES users(id),   -- NULL = available to everyone
  active INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS screenshots (
  uuid TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL REFERENCES users(id),
  session_uuid TEXT,
  captured_at TEXT,
  width INTEGER,
  height INTEGER,
  size_bytes INTEGER,
  content_type TEXT,
  upload_token TEXT NOT NULL,
  status TEXT NOT NULL,              -- pending | uploaded | complete
  created_at TEXT NOT NULL
);
"""


class Store:
    """One shared connection guarded by a lock (the API runs in a thread pool)."""

    def __init__(self, path: str):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        self.conn = sqlite3.connect(path, check_same_thread=False)
        self.conn.row_factory = sqlite3.Row
        self.conn.execute("PRAGMA foreign_keys = ON")
        self.conn.executescript(SCHEMA)
        self._migrate()
        self.lock = threading.RLock()

    def _migrate(self) -> None:
        """Adds columns introduced after a database was first created."""
        cols = {r[1] for r in self.conn.execute("PRAGMA table_info(work_sessions)")}
        if "break_type" not in cols:
            self.conn.execute("ALTER TABLE work_sessions ADD COLUMN break_type TEXT")
        if "task_id" not in cols:
            self.conn.execute("ALTER TABLE work_sessions ADD COLUMN task_id INTEGER")
        self.conn.commit()

    def all(self, sql: str, args=()) -> list[dict]:
        with self.lock:
            return [dict(r) for r in self.conn.execute(sql, args).fetchall()]

    def one(self, sql: str, args=()) -> dict | None:
        rows = self.all(sql, args)
        return rows[0] if rows else None

    def run(self, sql: str, args=()) -> None:
        with self.lock:
            self.conn.execute(sql, args)
            self.conn.commit()

    @contextmanager
    def write(self):
        """A transaction: commits on success, rolls back if the block raises."""
        with self.lock:
            try:
                yield self.conn
                self.conn.commit()
            except Exception:
                self.conn.rollback()
                raise


os.makedirs(SCREENSHOT_DIR, exist_ok=True)
store = Store(DB_PATH)
