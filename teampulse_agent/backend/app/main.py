"""TeamPulse local backend.

Serves the same /api/v1 surface the Flutter agent calls (see
lib/src/api/api_client.dart and lib/src/agent_controller.dart), plus
/api/v1/admin/* for the web dashboard served at /dashboard.

Error envelope: {"error": {"code": "...", "message": "..."}}, which is what
ApiClient._send parses. Success bodies are plain JSON objects.
"""

import hmac
import json
import os
import secrets
import sqlite3
import uuid
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from typing import Optional

from fastapi import APIRouter, Depends, FastAPI, Header, Query, Request, Response
from fastapi.exceptions import RequestValidationError
from fastapi.responses import FileResponse, JSONResponse, RedirectResponse
from pydantic import BaseModel

from . import db
from .db import store
from .request_log import RequestLogMiddleware
from .security import hash_password, verify_password

MAX_UPLOAD_BYTES = 15 * 1024 * 1024
TOKEN_TTL_SECONDS = 8 * 3600  # the live server's tokens last about 8 hours
STATIC_DIR = os.path.join(db.BASE_DIR, "static")

# Returned by GET /devices/config. Same keys the agent's TrackerConfig reads.
DEVICE_CONFIG = {
    "interval_seconds": 10,
    "idle_threshold_seconds": 120,
    "heartbeat_interval_seconds": 60,
    "screenshots": {"per_hour": 30},
    "max_batch_items": 100,
    "collect_mouse_counts": True,
    "collect_keyboard_counts": True,
    "excluded_identifiers": [],
    "tracking_enabled": True,
}

DEFAULT_POLICY = (
    "TeamPulse tracking policy\n\n"
    "While you are clocked in, the desktop agent records:\n"
    "- active, idle, away and break time\n"
    "- the name of the foreground application\n"
    "- counts of mouse clicks, mouse moves and keystrokes (never the keys typed)\n"
    "- periodic screenshots, with a notice each time one is taken\n\n"
    "Tracking stops when you clock out. Private browsing windows and locked screens are not captured."
)


class ApiError(Exception):
    def __init__(self, status: int, code: str, message: str):
        self.status = status
        self.code = code
        self.message = message


def _now() -> str:
    return datetime.now(timezone.utc).isoformat()


def _new_token() -> str:
    return secrets.token_urlsafe(32)


def create_user(email: str, name: str, password: str, role: str) -> None:
    store.run(
        "INSERT INTO users(email, name, password_hash, role) VALUES (?, ?, ?, ?)",
        (email.strip().lower(), name, hash_password(password), role),
    )


def seed() -> None:
    """First run only: create demo accounts and the initial policy."""
    if store.one("SELECT id FROM users LIMIT 1"):
        return
    create_user("admin@teampulse.local", "Admin", "admin123", "admin")
    create_user("employee@teampulse.local", "Demo Employee", "employee123", "employee")
    store.run(
        "INSERT INTO policies(id, title, body, created_at, active) VALUES ('policy-v1', ?, ?, ?, 1)",
        ("Tracking policy", DEFAULT_POLICY, _now()),
    )
    print(
        "TeamPulse: seeded admin@teampulse.local / admin123 and "
        "employee@teampulse.local / employee123. Change these before real use."
    )


DEMO_TASKS = [
    ("Client onboarding", "Operations"),
    ("Bug fixes", "Product"),
    ("Weekly report", "Admin"),
]


def seed_tasks() -> None:
    """Gives an empty task list a few demo tasks so the agent's picker has something to show."""
    if store.one("SELECT id FROM tasks LIMIT 1"):
        return
    for title, project in DEMO_TASKS:
        store.run(
            "INSERT INTO tasks(title, project, created_at) VALUES (?, ?, ?)", (title, project, _now())
        )


@asynccontextmanager
async def lifespan(_app: FastAPI):
    seed()
    seed_tasks()
    yield


class Enveloped(JSONResponse):
    """Wraps every success body as {"data": ...}, the way the live server does.

    The original agent reads `response["data"]` as a map and fails on a bare body.
    Errors keep the {"error": {...}} shape; files and uploads are not wrapped.
    """

    def render(self, content) -> bytes:
        return super().render({"data": content})


app = FastAPI(title="TeamPulse local backend", lifespan=lifespan)
app.add_middleware(RequestLogMiddleware)
api = APIRouter(prefix="/api/v1", default_response_class=Enveloped)


@app.exception_handler(ApiError)
async def _api_error(_req: Request, exc: ApiError):
    return JSONResponse(
        {"error": {"code": exc.code, "message": exc.message}}, status_code=exc.status
    )


@app.exception_handler(RequestValidationError)
async def _validation_error(_req: Request, _exc: RequestValidationError):
    return JSONResponse(
        {"error": {"code": "invalid_request", "message": "Invalid request body"}},
        status_code=422,
    )


# ---- auth helpers -----------------------------------------------------------


def current_user(authorization: Optional[str] = Header(default=None)) -> dict:
    if not authorization or not authorization.startswith("Bearer "):
        raise ApiError(401, "unauthorized", "Sign in required")
    row = store.one(
        """SELECT u.id, u.email, u.name, u.role, u.active, t.device_id
           FROM tokens t JOIN users u ON u.id = t.user_id
           WHERE t.token = ?""",
        (authorization[7:].strip(),),
    )
    if not row or not row["active"]:
        raise ApiError(401, "unauthorized", "Session expired")
    return row


def admin_user(user: dict = Depends(current_user)) -> dict:
    if user["role"] != "admin":
        raise ApiError(403, "forbidden", "Administrators only")
    return user


def _issue_token(user_id: int, device_id: Optional[str] = None) -> str:
    token = _new_token()
    store.run(
        "INSERT INTO tokens(token, user_id, device_id, created_at) VALUES (?, ?, ?, ?)",
        (token, user_id, device_id, _now()),
    )
    return token


def _open_session(user_id: int) -> Optional[dict]:
    return store.one(
        "SELECT * FROM work_sessions WHERE user_id = ? AND status != 'closed' "
        "ORDER BY started_at DESC LIMIT 1",
        (user_id,),
    )


def _employee_view(user: dict) -> dict:
    return {
        "id": user["id"],
        "employee_code": f"EMP-{user['id']:02d}",
        "full_name": user["name"],
        "email": user["email"],
        "name": user["name"],
        "role": user["role"],
        "status": "active" if user["active"] else "inactive",
    }


def _session_view(s: dict) -> dict:
    # Both naming styles: the reconstructed client reads session_*, the original may read
    # the plain names or a nested "session" object.
    session = {
        "uuid": s["uuid"],
        "session_uuid": s["uuid"],
        "status": s["status"],
        "session_status": s["status"],
        "started_at": s["started_at"],
        "session_started_at": s["started_at"],
        "ended_at": s.get("ended_at"),
        "on_break": s["status"] == "on_break",
        "user_paused": s["status"] == "paused",
        "break_type": s.get("break_type"),
        "task_id": s.get("task_id"),
    }
    return {**session, "session": dict(session), "current_time": _now()}


def _active_policy() -> dict:
    p = store.one("SELECT * FROM policies WHERE active = 1 ORDER BY created_at DESC LIMIT 1")
    if not p:
        raise ApiError(500, "no_policy", "No tracking policy is configured")
    return p


# ---- auth -------------------------------------------------------------------


class LoginBody(BaseModel):
    email: str
    password: str
    mfa_code: Optional[str] = None
    device: Optional[dict] = None


@api.post("/auth/login")
def login(body: LoginBody):
    user = store.one("SELECT * FROM users WHERE email = ?", (body.email.strip().lower(),))
    if not user or not verify_password(body.password, user["password_hash"]):
        raise ApiError(401, "invalid_credentials", "Email or password is incorrect")
    if not user["active"]:
        raise ApiError(403, "account_inactive", "Account is inactive")
    # Same fields as the live server's login response (the envelope adds "data").
    expires = datetime.fromtimestamp(datetime.now(timezone.utc).timestamp() + TOKEN_TTL_SECONDS, timezone.utc)
    return {
        "token": _issue_token(user["id"]),
        "token_type": "Bearer",
        "abilities": ["*"] if user["role"] == "admin" else ["agent"],
        "expires_at": expires.isoformat(),
        "employee": _employee_view(user),
    }


@api.post("/auth/logout")
def logout(authorization: Optional[str] = Header(default=None)):
    if authorization and authorization.startswith("Bearer "):
        store.run("DELETE FROM tokens WHERE token = ?", (authorization[7:].strip(),))
    return {"ok": True}


# ---- devices ----------------------------------------------------------------


@api.post("/devices/register")
def register_device(info: dict, user: dict = Depends(current_user)):
    device_id = str(uuid.uuid4())
    now = _now()
    store.run(
        "INSERT INTO devices(id, user_id, info, created_at, last_seen_at) VALUES (?, ?, ?, ?, ?)",
        (device_id, user["id"], json.dumps(info), now, now),
    )
    # The device token is a normal bearer token bound to this device.
    token = _issue_token(user["id"], device_id)
    device = {
        "id": device_id,
        "device_id": device_id,
        "device_uuid": device_id,
        "device_name": info.get("device_name") or info.get("name") or info.get("hostname"),
        "name": info.get("name") or info.get("hostname"),
        "hardware_id": info.get("hardware_id") or info.get("machine_id"),
        "platform": info.get("platform"),
        "os_version": info.get("os_version"),
        "agent_version": info.get("agent_version"),
        "hostname": info.get("hostname"),
        "status": "active",
    }
    return {**device, "device_token": token, "token": token, "device": device}


@api.get("/devices/config")
def device_config(_user: dict = Depends(current_user)):
    # Flat keys plus a nested copy, for clients that read data["config"].
    return {**DEVICE_CONFIG, "config": DEVICE_CONFIG}


@api.get("/devices/permissions")
def device_permissions(_user: dict = Depends(current_user)):
    return {"screen_capture": "granted", "activity_tracking": "granted"}


@api.post("/devices/heartbeat")
def heartbeat(body: dict, user: dict = Depends(current_user)):
    now = _now()
    if user["device_id"]:
        store.run("UPDATE devices SET last_seen_at = ? WHERE id = ?", (now, user["device_id"]))
    clocked_out = False
    session_uuid = body.get("session_uuid")
    if session_uuid:
        s = store.one(
            "SELECT status FROM work_sessions WHERE uuid = ? AND user_id = ?",
            (session_uuid, user["id"]),
        )
        clocked_out = s is None or s["status"] == "closed"
    return {"current_time": now, "clocked_out": clocked_out}


# ---- work sessions ----------------------------------------------------------


@api.post("/work-sessions/start")
def start_session(body: dict, user: dict = Depends(current_user)):
    existing = _open_session(user["id"])
    if existing:
        return _session_view(existing)

    policy = _active_policy()
    sent_version = body.get("policy_version_id")
    if sent_version is not None and sent_version != policy["id"]:
        raise ApiError(409, "policy_version_outdated", "The tracking policy has changed")
    acked = store.one(
        "SELECT 1 FROM acknowledgements WHERE user_id = ? AND policy_version_id = ?",
        (user["id"], policy["id"]),
    )
    if not acked:
        raise ApiError(403, "policy_not_acknowledged", "Acknowledge the tracking policy first")

    session_uuid = str(uuid.uuid4())
    now = _now()
    store.run(
        "INSERT INTO work_sessions(uuid, user_id, device_id, status, started_at, policy_version_id, task_id) "
        "VALUES (?, ?, ?, 'working', ?, ?, ?)",
        (session_uuid, user["id"], user["device_id"], now, policy["id"],
         body.get("task_id") if isinstance(body.get("task_id"), int) else None),
    )
    return _session_view({"uuid": session_uuid, "status": "working", "started_at": now})


@api.get("/work-sessions/current")
def current_session(user: dict = Depends(current_user)):
    s = _open_session(user["id"])
    if not s:
        raise ApiError(404, "not_found", "No open work session")
    return _session_view(s)


def _owned_open_session(session_uuid: str, user: dict) -> dict:
    s = store.one(
        "SELECT * FROM work_sessions WHERE uuid = ? AND user_id = ? AND status != 'closed'",
        (session_uuid, user["id"]),
    )
    if not s:
        raise ApiError(404, "not_found", "No open work session with that id")
    return s


def _set_session(session_uuid: str, **cols) -> dict:
    sets = ", ".join(f"{k} = ?" for k in cols)
    store.run(f"UPDATE work_sessions SET {sets} WHERE uuid = ?", (*cols.values(), session_uuid))
    return _session_view(store.one("SELECT * FROM work_sessions WHERE uuid = ?", (session_uuid,)))


@api.post("/work-sessions/{session_uuid}/break")
def session_break(session_uuid: str, body: dict | None = None, user: dict = Depends(current_user)):
    _owned_open_session(session_uuid, user)
    return _set_session(session_uuid, status="on_break", break_type=_break_type(body or {}))


@api.post("/work-sessions/{session_uuid}/pause")
def session_pause(session_uuid: str, user: dict = Depends(current_user)):
    _owned_open_session(session_uuid, user)
    return _set_session(session_uuid, status="paused", break_type=None)


@api.post("/work-sessions/{session_uuid}/resume")
def session_resume(session_uuid: str, user: dict = Depends(current_user)):
    _owned_open_session(session_uuid, user)
    return _set_session(session_uuid, status="working", break_type=None)


@api.post("/work-sessions/{session_uuid}/stop")
def session_stop(session_uuid: str, body: dict | None = None, user: dict = Depends(current_user)):
    _owned_open_session(session_uuid, user)
    return _set_session(session_uuid, status="closed", break_type=None,
                        ended_at=(body or {}).get("at") or _now())


# ---- policy -----------------------------------------------------------------


@api.get("/tracking-policy")
def tracking_policy(user: dict = Depends(current_user)):
    p = _active_policy()
    acked = bool(
        store.one(
            "SELECT 1 AS ok FROM acknowledgements WHERE user_id = ? AND policy_version_id = ?",
            (user["id"], p["id"]),
        )
    )
    policy = {
        "id": p["id"],
        "policy_version_id": p["id"],
        "version": p["id"],
        "title": p["title"],
        "body": p["body"],
        "content": p["body"],
        "text": p["body"],
        "created_at": p["created_at"],
        "policy_acknowledged": acked,
        "requires_acknowledgment": not acked,
    }
    return {**policy, "policy": dict(policy)}


class AcknowledgeBody(BaseModel):
    policy_version_id: str


@api.post("/tracking-policy/acknowledge")
def acknowledge_policy(body: AcknowledgeBody, user: dict = Depends(current_user)):
    policy = _active_policy()
    if body.policy_version_id != policy["id"]:
        raise ApiError(409, "policy_version_outdated", "The tracking policy has changed")
    store.run(
        "INSERT OR IGNORE INTO acknowledgements(user_id, policy_version_id, acknowledged_at) "
        "VALUES (?, ?, ?)",
        (user["id"], policy["id"], _now()),
    )
    return {"acknowledged": True, "policy_version_id": policy["id"]}


# ---- telemetry sync ---------------------------------------------------------


@api.post("/sync/batch")
def sync_batch(body: dict, user: dict = Depends(current_user)):
    batch_uuid = body.get("batch_uuid")
    items = body.get("items")
    if not batch_uuid or not isinstance(items, list):
        raise ApiError(400, "invalid_batch", "Malformed batch")
    parsed = [_parse_sync_item(it) for it in items]
    if any(p is None for p in parsed):
        raise ApiError(400, "invalid_batch", "Each item needs an id (uuid or event_uuid) and a kind")

    now = _now()
    with store.write() as c:
        # Retried batches are acknowledged without being applied twice.
        if c.execute("SELECT 1 FROM batches WHERE batch_uuid = ?", (batch_uuid,)).fetchone():
            return {"batch_uuid": batch_uuid, "accepted": 0, "duplicate": True, "current_time": now}

        for item_id, kind, payload, session_uuid in parsed:
            c.execute(
                "INSERT OR IGNORE INTO events(uuid, batch_uuid, user_id, session_uuid, kind, payload, received_at) "
                "VALUES (?, ?, ?, ?, ?, ?, ?)",
                (item_id, batch_uuid, user["id"], session_uuid, kind, _json(payload), now),
            )
            if kind == "break_start":
                c.execute(
                    "UPDATE work_sessions SET status = 'on_break', break_type = ? "
                    "WHERE uuid = ? AND user_id = ? AND status = 'working'",
                    (_break_type(payload), session_uuid, user["id"]),
                )
            elif kind == "break_end":
                c.execute(
                    "UPDATE work_sessions SET status = 'working', break_type = NULL "
                    "WHERE uuid = ? AND user_id = ? AND status = 'on_break'",
                    (session_uuid, user["id"]),
                )
            if kind == "activity" and isinstance(payload.get("task_id"), int):
                c.execute(
                    "UPDATE work_sessions SET task_id = ? WHERE uuid = ? AND user_id = ? AND status != 'closed'",
                    (payload["task_id"], session_uuid, user["id"]),
                )
            elif kind == "task_switch":
                task_id = payload.get("task_id")
                c.execute(
                    "UPDATE work_sessions SET task_id = ? WHERE uuid = ? AND user_id = ? AND status != 'closed'",
                    (task_id if isinstance(task_id, int) else None, session_uuid, user["id"]),
                )
            elif kind == "clock_out":
                c.execute(
                    "UPDATE work_sessions SET status = 'closed', ended_at = ? "
                    "WHERE uuid = ? AND user_id = ? AND status != 'closed'",
                    (payload.get("at") or now, session_uuid, user["id"]),
                )
        c.execute(
            "INSERT INTO batches(batch_uuid, received_at, item_count) VALUES (?, ?, ?)",
            (batch_uuid, now, len(items)),
        )
    return {"batch_uuid": batch_uuid, "accepted": len(items), "current_time": now}


BREAK_TYPES = ("lunch", "short", "prayer", "personal")


def _break_type(payload: dict) -> str:
    t = payload.get("reason") or payload.get("break_type")
    return t if t in BREAK_TYPES else "short"


_ITEM_META_KEYS = {"uuid", "event_uuid", "id", "kind", "type", "event_type", "payload"}


def _parse_sync_item(it) -> Optional[tuple]:
    """(id, kind, payload, session_uuid) from either client's item format, or None if unusable.

    The reconstructed client sends {"uuid", "kind", "payload": {...}}; the original
    may use "event_uuid" / "type" and put the fields at the top level.
    """
    if not isinstance(it, dict):
        return None
    item_id = it.get("uuid") or it.get("event_uuid") or it.get("id")
    kind = it.get("kind") or it.get("type") or it.get("event_type")
    if not item_id or not kind:
        return None
    payload = it.get("payload")
    if not isinstance(payload, dict):
        payload = {k: v for k, v in it.items() if k not in _ITEM_META_KEYS}
    session_uuid = payload.get("session_uuid") or it.get("session_uuid")
    return str(item_id), str(kind), payload, session_uuid


def _json(value) -> str:
    import json

    return json.dumps(value)


# ---- screenshots ------------------------------------------------------------


@api.post("/screenshots/initiate")
def initiate_screenshot(body: dict, request: Request, user: dict = Depends(current_user)):
    shot_uuid = body.get("screenshot_uuid")
    if not shot_uuid:
        raise ApiError(400, "invalid_request", "screenshot_uuid is required")
    size = int(body.get("size_bytes") or 0)
    if size > MAX_UPLOAD_BYTES:
        raise ApiError(413, "too_large", "Screenshot is too large")

    open_session = _open_session(user["id"])
    upload_token = secrets.token_urlsafe(24)
    store.run(
        "INSERT OR REPLACE INTO screenshots(uuid, user_id, session_uuid, captured_at, width, height, "
        "size_bytes, content_type, upload_token, status, created_at) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', ?)",
        (
            shot_uuid,
            user["id"],
            open_session["uuid"] if open_session else None,
            body.get("captured_at"),
            body.get("screen_width"),
            body.get("screen_height"),
            size,
            body.get("mime_type") or body.get("content_type") or "image/jpeg",
            upload_token,
            _now(),
        ),
    )
    # Like the live server: the agent then POSTs the image to /screenshots/{id}/upload.
    return {"screenshot_uuid": shot_uuid, "id": shot_uuid, "status": "pending"}


def _multipart_file(content_type: str, raw: bytes, field: str) -> Optional[bytes]:
    """The bytes of one file part of a multipart/form-data body (stdlib only)."""
    from email.parser import BytesParser
    from email.policy import HTTP

    msg = BytesParser(policy=HTTP).parsebytes(
        b"Content-Type: " + content_type.encode("latin-1") + b"\r\n\r\n" + raw
    )
    if not msg.is_multipart():
        return None
    first = None
    for part in msg.iter_parts():
        if part.get_filename() is None:
            continue
        data = part.get_payload(decode=True) or b""
        if part.get_param("name", header="content-disposition") == field:
            return data
        first = first if first is not None else data
    return first


@api.post("/screenshots/{shot_uuid}/upload")
async def upload_screenshot_multipart(shot_uuid: str, request: Request, user: dict = Depends(current_user)):
    row = store.one("SELECT status FROM screenshots WHERE uuid = ? AND user_id = ?", (shot_uuid, user["id"]))
    if not row:
        raise ApiError(404, "not_found", "Unknown screenshot; call /screenshots/initiate first")
    ctype = request.headers.get("content-type", "")
    if not ctype.startswith("multipart/form-data"):
        raise ApiError(415, "unsupported_media_type", "Send the image as multipart/form-data")
    raw = await request.body()
    if len(raw) > MAX_UPLOAD_BYTES + 64 * 1024:
        raise ApiError(413, "too_large", "Screenshot is too large")
    data = _multipart_file(ctype, raw, "image")
    if not data:
        raise ApiError(422, "validation_failed", "The image field is required")
    with open(os.path.join(db.SCREENSHOT_DIR, f"{shot_uuid}.jpg"), "wb") as f:
        f.write(data)
    store.run("UPDATE screenshots SET status = 'uploaded', size_bytes = ? WHERE uuid = ?", (len(data), shot_uuid))
    return {"screenshot_uuid": shot_uuid, "status": "uploaded", "size_bytes": len(data)}


@api.post("/screenshots/{shot_uuid}/failed")
def fail_screenshot(shot_uuid: str, body: dict | None = None, user: dict = Depends(current_user)):
    row = store.one("SELECT status FROM screenshots WHERE uuid = ? AND user_id = ?", (shot_uuid, user["id"]))
    if not row:
        raise ApiError(404, "not_found", "Unknown screenshot")
    store.run("UPDATE screenshots SET status = 'failed' WHERE uuid = ?", (shot_uuid,))
    return {"screenshot_uuid": shot_uuid, "status": "failed", "reason": (body or {}).get("reason")}


@api.put("/uploads/{shot_uuid}")
async def upload_screenshot(shot_uuid: str, request: Request, token: str = Query(default="")):
    row = store.one("SELECT upload_token FROM screenshots WHERE uuid = ?", (shot_uuid,))
    if not row or not hmac.compare_digest(row["upload_token"], token):
        raise ApiError(403, "forbidden", "Upload not authorised")
    data = await request.body()
    if len(data) > MAX_UPLOAD_BYTES:
        raise ApiError(413, "too_large", "Screenshot is too large")
    with open(os.path.join(db.SCREENSHOT_DIR, f"{shot_uuid}.jpg"), "wb") as f:
        f.write(data)
    store.run(
        "UPDATE screenshots SET status = 'uploaded', size_bytes = ? WHERE uuid = ?",
        (len(data), shot_uuid),
    )
    return Response(status_code=200)


@api.post("/screenshots/{shot_uuid}/complete")
def complete_screenshot(shot_uuid: str, body: dict | None = None, user: dict = Depends(current_user)):
    row = store.one(
        "SELECT status FROM screenshots WHERE uuid = ? AND user_id = ?", (shot_uuid, user["id"])
    )
    if not row:
        raise ApiError(404, "not_found", "Unknown screenshot")
    if row["status"] == "pending":
        raise ApiError(409, "upload_missing", "The image has not been uploaded yet")
    store.run("UPDATE screenshots SET status = 'complete' WHERE uuid = ?", (shot_uuid,))
    return {"screenshot_uuid": shot_uuid, "status": "complete"}


# ---- admin (dashboard) ------------------------------------------------------


@api.get("/admin/overview")
def admin_overview(_admin: dict = Depends(admin_user)):
    def count(sql: str) -> int:
        return store.one(sql)["c"]

    return {
        "employees": count("SELECT COUNT(*) AS c FROM users WHERE role = 'employee' AND active = 1"),
        "devices": count("SELECT COUNT(*) AS c FROM devices"),
        "working_now": count("SELECT COUNT(*) AS c FROM work_sessions WHERE status = 'working'"),
        "on_break_now": count("SELECT COUNT(*) AS c FROM work_sessions WHERE status = 'on_break'"),
        "screenshots": count("SELECT COUNT(*) AS c FROM screenshots WHERE status = 'complete'"),
        "events": count("SELECT COUNT(*) AS c FROM events"),
    }


@api.get("/admin/employees")
def admin_employees(_admin: dict = Depends(admin_user)):
    return store.all(
        """SELECT u.id, u.email, u.name, u.role, u.active,
             (SELECT s.status FROM work_sessions s
                WHERE s.user_id = u.id AND s.status != 'closed'
                ORDER BY s.started_at DESC LIMIT 1) AS session_status,
             (SELECT MAX(d.last_seen_at) FROM devices d WHERE d.user_id = u.id) AS last_seen_at,
             (SELECT COUNT(*) FROM devices d WHERE d.user_id = u.id) AS device_count
           FROM users u ORDER BY u.email"""
    )


class NewUser(BaseModel):
    email: str
    name: str
    password: str
    role: str = "employee"


@api.post("/admin/users")
def admin_create_user(body: NewUser, _admin: dict = Depends(admin_user)):
    if body.role not in ("employee", "admin"):
        raise ApiError(400, "invalid_request", "Role must be employee or admin")
    try:
        create_user(body.email, body.name, body.password, body.role)
    except sqlite3.IntegrityError:
        raise ApiError(409, "email_taken", "That email already has an account")
    return {"ok": True}


@api.get("/admin/activity")
def admin_activity(hours: int = Query(default=24, ge=1, le=24 * 90), _admin: dict = Depends(admin_user)):
    cutoff = datetime.fromtimestamp(datetime.now(timezone.utc).timestamp() - hours * 3600, timezone.utc)
    return store.all(
        """SELECT u.id AS user_id, u.email, u.name,
             COALESCE(SUM(json_extract(e.payload, '$.active_seconds')), 0) AS active_seconds,
             COALESCE(SUM(json_extract(e.payload, '$.idle_seconds')), 0)   AS idle_seconds,
             COALESCE(SUM(json_extract(e.payload, '$.away_seconds')), 0)   AS away_seconds,
             COALESCE(SUM(json_extract(e.payload, '$.break_seconds')), 0)  AS break_seconds,
             COALESCE(SUM(json_extract(e.payload, '$.mouse_click_count')), 0) AS mouse_clicks,
             COALESCE(SUM(json_extract(e.payload, '$.keyboard_count')), 0)    AS keystrokes
           FROM users u
           LEFT JOIN events e ON e.user_id = u.id AND e.kind = 'activity' AND e.received_at >= ?
           WHERE u.role = 'employee'
           GROUP BY u.id ORDER BY active_seconds DESC""",
        (cutoff.isoformat(),),
    )


@api.get("/admin/events")
def admin_events(
    limit: int = Query(default=50, ge=1, le=500),
    user_id: Optional[int] = None,
    _admin: dict = Depends(admin_user),
):
    sql = (
        "SELECT e.kind, e.payload, e.received_at, e.session_uuid, u.email "
        "FROM events e JOIN users u ON u.id = e.user_id "
    )
    args: tuple = ()
    if user_id is not None:
        sql += "WHERE e.user_id = ? "
        args = (user_id,)
    sql += "ORDER BY e.received_at DESC LIMIT ?"
    rows = store.all(sql, args + (limit,))
    import json

    for r in rows:
        r["payload"] = json.loads(r["payload"])
    return rows


@api.get("/admin/screenshots")
def admin_screenshots(
    user_id: Optional[int] = None,
    limit: int = Query(default=48, ge=1, le=200),
    _admin: dict = Depends(admin_user),
):
    sql = (
        "SELECT s.uuid, s.captured_at, s.width, s.height, s.size_bytes, s.session_uuid, u.email "
        "FROM screenshots s JOIN users u ON u.id = s.user_id WHERE s.status IN ('uploaded', 'complete') "
    )
    args: tuple = ()
    if user_id is not None:
        sql += "AND s.user_id = ? "
        args = (user_id,)
    sql += "ORDER BY s.captured_at DESC LIMIT ?"
    return store.all(sql, args + (limit,))


@api.get("/admin/screenshots/{shot_uuid}/image")
def admin_screenshot_image(shot_uuid: str, _admin: dict = Depends(admin_user)):
    row = store.one("SELECT status FROM screenshots WHERE uuid = ?", (shot_uuid,))
    path = os.path.join(db.SCREENSHOT_DIR, f"{shot_uuid}.jpg")
    if not row or not os.path.exists(path):
        raise ApiError(404, "not_found", "Screenshot not found")
    return FileResponse(path, media_type="image/jpeg")


class PolicyBody(BaseModel):
    title: str = "Tracking policy"
    body: str


@api.put("/admin/policy")
def admin_set_policy(body: PolicyBody, _admin: dict = Depends(admin_user)):
    """Publishing a new policy gives it a new version id, so everyone must acknowledge it again."""
    policy_id = f"policy-{uuid.uuid4().hex[:8]}"
    with store.write() as c:
        c.execute("UPDATE policies SET active = 0")
        c.execute(
            "INSERT INTO policies(id, title, body, created_at, active) VALUES (?, ?, ?, ?, 1)",
            (policy_id, body.title, body.body, _now()),
        )
    return {"policy_version_id": policy_id}


# ---- employee self-service (/me) --------------------------------------------
# Read-only views of the signed-in employee's own data, for the /me page.

ACTIVITY_TOTALS = """
  COALESCE(SUM(json_extract(payload, '$.active_seconds')), 0)     AS active_seconds,
  COALESCE(SUM(json_extract(payload, '$.idle_seconds')), 0)       AS idle_seconds,
  COALESCE(SUM(json_extract(payload, '$.away_seconds')), 0)       AS away_seconds,
  COALESCE(SUM(json_extract(payload, '$.break_seconds')), 0)      AS break_seconds,
  COALESCE(SUM(json_extract(payload, '$.mouse_click_count')), 0) AS mouse_clicks,
  COALESCE(SUM(json_extract(payload, '$.mouse_move_count')), 0)  AS mouse_moves,
  COALESCE(SUM(json_extract(payload, '$.keyboard_count')), 0)    AS keystrokes,
  COALESCE(SUM(json_extract(payload, '$.app_switch_count')), 0)  AS app_switches
"""


def _parse_json(text):
    try:
        return json.loads(text) if text else None
    except (TypeError, ValueError):
        return text


@api.get("/auth/me")
def auth_me(user: dict = Depends(current_user)):
    return {"employee": _employee_view(user), "server_time": _now()}


def _page(request: Request, rows: list[dict]) -> JSONResponse:
    """The live server's paginated list shape: {"data": [...], "links": {...}, "meta": {...}}."""
    path = str(request.url).split("?")[0]
    return JSONResponse({
        "data": rows,
        "links": {"first": f"{path}?page=1", "last": f"{path}?page=1", "prev": None, "next": None},
        "meta": {"current_page": 1, "last_page": 1, "per_page": max(len(rows), 50),
                 "total": len(rows), "path": path},
    })


@api.get("/tasks")
def list_tasks(request: Request, user: dict = Depends(current_user)):
    """Active tasks assigned to this user or to everyone."""
    rows = store.all(
        "SELECT id, title, project FROM tasks WHERE active = 1 AND (user_id IS NULL OR user_id = ?) "
        "ORDER BY project, title",
        (user["id"],),
    )
    return _page(request, [
        {"id": r["id"], "title": r["title"], "project_id": None, "project": {"name": r["project"]} if r["project"] else None}
        for r in rows
    ])


@api.get("/projects")
def list_projects(request: Request, _user: dict = Depends(current_user)):
    rows = store.all("SELECT DISTINCT project FROM tasks WHERE project IS NOT NULL ORDER BY project")
    return _page(request, [{"id": i + 1, "name": r["project"]} for i, r in enumerate(rows)])


@api.get("/me/summary")
def me_summary(user: dict = Depends(current_user)):
    midnight = datetime.now(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
    open_session = _open_session(user["id"])
    policy = store.one("SELECT id FROM policies WHERE active = 1 ORDER BY created_at DESC LIMIT 1")
    acked = bool(
        policy
        and store.one(
            "SELECT 1 AS ok FROM acknowledgements WHERE user_id = ? AND policy_version_id = ?",
            (user["id"], policy["id"]),
        )
    )
    devices = store.all(
        "SELECT id, info, created_at, last_seen_at FROM devices WHERE user_id = ? ORDER BY created_at DESC",
        (user["id"],),
    )
    for d in devices:
        d["info"] = _parse_json(d["info"])
    today = store.one(
        f"SELECT {ACTIVITY_TOTALS} FROM events WHERE user_id = ? AND kind = 'activity' AND received_at >= ?",
        (user["id"], midnight.isoformat()),
    )
    return {
        "user": {"id": user["id"], "email": user["email"], "name": user["name"], "role": user["role"]},
        "session": _session_view(open_session) if open_session else None,
        "policy_version_id": policy["id"] if policy else None,
        "policy_acknowledged": acked,
        "devices": devices,
        "today": today,
    }


@api.get("/me/sessions")
def me_sessions(user: dict = Depends(current_user)):
    rows = store.all(
        "SELECT uuid, status, started_at, ended_at, device_id, policy_version_id FROM work_sessions "
        "WHERE user_id = ? ORDER BY started_at DESC LIMIT 50",
        (user["id"],),
    )
    for r in rows:
        r["totals"] = store.one(
            f"SELECT {ACTIVITY_TOTALS} FROM events WHERE session_uuid = ? AND kind = 'activity'",
            (r["uuid"],),
        )
    return rows


@api.get("/me/events")
def me_events(limit: int = Query(default=100, ge=1, le=500), user: dict = Depends(current_user)):
    rows = store.all(
        "SELECT kind, payload, received_at, session_uuid, batch_uuid FROM events "
        "WHERE user_id = ? ORDER BY received_at DESC LIMIT ?",
        (user["id"], limit),
    )
    for r in rows:
        r["payload"] = _parse_json(r["payload"])
    return rows


@api.get("/me/requests")
def me_requests(limit: int = Query(default=100, ge=1, le=500), user: dict = Depends(current_user)):
    """Every request the agent sent under this account, with the JSON body it sent."""
    rows = store.all(
        "SELECT at, method, path, status, body FROM api_log WHERE user_id = ? ORDER BY id DESC LIMIT ?",
        (user["id"], limit),
    )
    for r in rows:
        r["body"] = _parse_json(r["body"])
    return rows


@api.get("/me/screenshots")
def me_screenshots(user: dict = Depends(current_user)):
    return store.all(
        "SELECT uuid, captured_at, width, height, size_bytes, session_uuid FROM screenshots "
        "WHERE user_id = ? AND status IN ('uploaded', 'complete') ORDER BY captured_at DESC LIMIT 60",
        (user["id"],),
    )


@api.get("/me/screenshots/{shot_uuid}/image")
def me_screenshot_image(shot_uuid: str, user: dict = Depends(current_user)):
    row = store.one("SELECT 1 AS ok FROM screenshots WHERE uuid = ? AND user_id = ?", (shot_uuid, user["id"]))
    path = os.path.join(db.SCREENSHOT_DIR, f"{shot_uuid}.jpg")
    if not row or not os.path.exists(path):
        raise ApiError(404, "not_found", "Screenshot not found")
    return FileResponse(path, media_type="image/jpeg")


app.include_router(api)


@app.get("/", include_in_schema=False)
def root():
    return RedirectResponse("/dashboard")


@app.get("/dashboard", include_in_schema=False)
def dashboard():
    return FileResponse(os.path.join(STATIC_DIR, "dashboard.html"), media_type="text/html")


@app.get("/me", include_in_schema=False)
def employee_page():
    return FileResponse(os.path.join(STATIC_DIR, "me.html"), media_type="text/html")
