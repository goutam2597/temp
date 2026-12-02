"""Records each /api/v1 call the agent makes, so the employee page can show exactly what was sent.

Pure ASGI middleware: it wraps `receive` to capture the request body while the
app reads it, then stores one row per call after the response is sent.
"""

import json
from datetime import datetime, timezone

from .db import store

MAX_BODY_CHARS = 20_000
CREDENTIAL_PATHS = ("/api/v1/auth/login",)


def _now() -> str:
    return datetime.now(timezone.utc).isoformat()


def _user_id(auth_header: str, path: str, body: bytes) -> int | None:
    if auth_header.startswith("Bearer "):
        row = store.one("SELECT user_id FROM tokens WHERE token = ?", (auth_header[7:].strip(),))
        return row["user_id"] if row else None
    if path in CREDENTIAL_PATHS:
        # Sign-in has no token yet: attribute the attempt to the account named by its email.
        try:
            email = json.loads(body).get("email", "")
        except (ValueError, AttributeError):
            return None
        row = store.one("SELECT id FROM users WHERE email = ?", (str(email).strip().lower(),))
        return row["id"] if row else None
    return None


def _body_for_log(path: str, body: bytes, content_type: str) -> str:
    if path in CREDENTIAL_PATHS:
        return "[not recorded: contains credentials]"
    if path.startswith("/api/v1/uploads/") or content_type.startswith("image/"):
        return f"[image, {len(body)} bytes]"
    text = body.decode("utf-8", errors="replace")
    if len(text) > MAX_BODY_CHARS:
        text = text[:MAX_BODY_CHARS] + "...[truncated]"
    return text


class RequestLogMiddleware:
    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        path = scope.get("path", "")
        # The employee page's own reads are not logged, so the log shows only agent traffic.
        if scope["type"] != "http" or not path.startswith("/api/v1") or path.startswith("/api/v1/me"):
            return await self.app(scope, receive, send)

        chunks: list[bytes] = []
        status = {"code": None}

        async def recv():
            message = await receive()
            if message["type"] == "http.request":
                chunks.append(message.get("body", b""))
            return message

        async def send_wrapper(message):
            if message["type"] == "http.response.start":
                status["code"] = message["status"]
            await send(message)

        headers = {k.lower(): v for k, v in scope.get("headers", [])}
        content_type = headers.get(b"content-type", b"").decode(errors="ignore")
        auth = headers.get(b"authorization", b"").decode(errors="ignore")

        await self.app(scope, recv, send_wrapper)

        try:
            body = b"".join(chunks)
            uid = _user_id(auth, path, body)
            store.run(
                "INSERT INTO api_log(at, user_id, method, path, status, body) VALUES (?, ?, ?, ?, ?, ?)",
                (
                    _now(),
                    uid,
                    scope.get("method", ""),
                    path,
                    status["code"],
                    _body_for_log(path, body, content_type) if chunks else None,
                ),
            )
            store.run("DELETE FROM api_log WHERE id NOT IN (SELECT id FROM api_log ORDER BY id DESC LIMIT 2000)")
        except Exception:
            # Logging must never break the agent's request.
            pass
