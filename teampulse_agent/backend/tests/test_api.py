"""End-to-end check of the agent's API flow against the local backend."""

import os
import sys
import tempfile
from urllib.parse import urlparse

os.environ["TEAMPULSE_DATA_DIR"] = tempfile.mkdtemp(prefix="teampulse-test-")
sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from fastapi.testclient import TestClient  # noqa: E402

from app.main import app  # noqa: E402

API = "/api/v1"


def _login(c, email, password):
    r = c.post(f"{API}/auth/login", json={"email": email, "password": password})
    assert r.status_code == 200, r.text
    return r.json()["data"]["token"]


def test_agent_flow_and_dashboard():
    with TestClient(app) as c:
        # Wrong password: the agent maps invalid_credentials to a friendly message.
        bad = c.post(f"{API}/auth/login", json={"email": "employee@teampulse.local", "password": "nope"})
        assert bad.status_code == 401
        assert bad.json()["error"]["code"] == "invalid_credentials"

        # Unauthenticated calls get the 401 that triggers the agent's sign-out path.
        assert c.get(f"{API}/devices/config").status_code == 401

        token = _login(c, "employee@teampulse.local", "employee123")
        auth = {"Authorization": f"Bearer {token}"}

        dev = c.post(f"{API}/devices/register", json={"machine_id": "test-pc", "platform": "windows"}, headers=auth).json()["data"]
        dh = {"Authorization": f"Bearer {dev['device_token']}"}

        cfg = c.get(f"{API}/devices/config", headers=dh).json()["data"]
        assert cfg["tracking_enabled"] is True
        assert cfg["screenshots"]["per_hour"] > 0

        policy = c.get(f"{API}/tracking-policy", headers=dh).json()["data"]
        pid = policy["policy_version_id"]

        # Clocking in before acknowledging the policy is refused.
        r = c.post(f"{API}/work-sessions/start", json={"policy_version_id": pid}, headers=dh)
        assert r.status_code == 403

        assert c.post(f"{API}/tracking-policy/acknowledge", json={"policy_version_id": pid}, headers=dh).status_code == 200

        # No open session yet: 404 means "idle" to the agent.
        assert c.get(f"{API}/work-sessions/current", headers=dh).status_code == 404

        s = c.post(f"{API}/work-sessions/start", json={"policy_version_id": pid}, headers=dh).json()["data"]
        sid = s["session_uuid"]
        assert s["session_status"] == "working"

        activity = {
            "session_uuid": sid, "started_at": "2026-11-28T10:00:00+00:00", "ended_at": "2026-11-28T10:01:00+00:00",
            "active_seconds": 60, "idle_seconds": 0, "input_seconds": 40, "away_seconds": 0, "break_seconds": 0,
            "unknown_seconds": 0, "mouse_click_count": 12, "mouse_move_count": 80, "keyboard_count": 150,
            "app_switch_count": 1, "foreground_app": "Code.exe",
        }
        batch = {
            "batch_uuid": "batch-1", "clock_skew_seconds": 0,
            "items": [
                {"uuid": "item-1", "kind": "activity", "payload": activity},
                {"uuid": "item-2", "kind": "break_start", "payload": {"session_uuid": sid}},
            ],
        }
        assert c.post(f"{API}/sync/batch", json=batch, headers=dh).status_code == 200
        assert c.get(f"{API}/work-sessions/current", headers=dh).json()["data"]["session_status"] == "on_break"

        # A retried batch must not be applied twice.
        again = c.post(f"{API}/sync/batch", json=batch, headers=dh).json()["data"]
        assert again["duplicate"] is True

        # Screenshot, the live server's flow: initiate (no upload_url), multipart
        # POST /screenshots/{id}/upload with the bearer token, complete.
        jpeg = b"\xff\xd8\xff\xd9"
        shot = {"screenshot_uuid": "shot-1", "captured_at": "2026-11-28T10:02:00+00:00",
                "screen_width": 1920, "screen_height": 1080, "size_bytes": 4, "mime_type": "image/jpeg"}
        init = c.post(f"{API}/screenshots/initiate", json=shot, headers=dh).json()["data"]
        assert "upload_url" not in init and init["screenshot_uuid"] == "shot-1"

        # Completing before the image arrives is refused; so is an upload without sign-in.
        assert c.post(f"{API}/screenshots/shot-1/complete", headers=dh).status_code == 409
        files = {"image": ("screenshot.jpg", jpeg, "image/jpeg")}
        assert c.post(f"{API}/screenshots/shot-1/upload", files=files).status_code == 401

        up = c.post(f"{API}/screenshots/shot-1/upload", files=files,
                    data={"screenshot_uuid": "shot-1"}, headers=dh)
        assert up.status_code == 200, up.text
        assert up.json()["data"]["size_bytes"] == len(jpeg)
        assert c.post(f"{API}/screenshots/shot-1/complete", json={}, headers=dh).json()["data"]["status"] == "complete"

        # A screenshot the agent gives up on is reported as failed.
        c.post(f"{API}/screenshots/initiate", json={**shot, "screenshot_uuid": "shot-2"}, headers=dh)
        failed = c.post(f"{API}/screenshots/shot-2/failed", json={"reason": "upload: http_500"}, headers=dh)
        assert failed.json()["data"]["status"] == "failed"
        assert c.post(f"{API}/screenshots/nope/upload", files=files, headers=dh).status_code == 404

        end = {"batch_uuid": "batch-2", "clock_skew_seconds": 0,
               "items": [{"uuid": "item-3", "kind": "clock_out", "payload": {"session_uuid": sid}}]}
        assert c.post(f"{API}/sync/batch", json=end, headers=dh).status_code == 200
        assert c.get(f"{API}/work-sessions/current", headers=dh).status_code == 404
        assert c.post(f"{API}/devices/heartbeat", json={"session_uuid": sid}, headers=dh).json()["data"]["clocked_out"] is True

        # Admin dashboard API.
        admin = _login(c, "admin@teampulse.local", "admin123")
        ah = {"Authorization": f"Bearer {admin}"}
        assert c.get(f"{API}/admin/overview", headers=ah).json()["data"]["employees"] == 1
        totals = c.get(f"{API}/admin/activity?hours=24", headers=ah).json()["data"]
        emp = next(r for r in totals if r["email"] == "employee@teampulse.local")
        assert emp["active_seconds"] == 60
        assert emp["mouse_clicks"] == 12
        img = c.get(f"{API}/admin/screenshots/shot-1/image", headers=ah)
        assert img.status_code == 200 and img.headers["content-type"] == "image/jpeg"

        # Employees cannot use admin endpoints.
        assert c.get(f"{API}/admin/overview", headers=auth).status_code == 403

        # Publishing a new policy invalidates the old acknowledgement.
        new = c.put(f"{API}/admin/policy", json={"title": "v2", "body": "New rules"}, headers=ah).json()["data"]
        assert new["policy_version_id"] != pid
        r = c.post(f"{API}/work-sessions/start", json={"policy_version_id": pid}, headers=dh)
        assert r.status_code == 409
        assert r.json()["error"]["code"] == "policy_version_outdated"

        # Dashboard page is served.
        assert c.get("/dashboard").status_code == 200


def test_employee_page_endpoints_and_request_log():
    with TestClient(app) as c:
        token = _login(c, "employee@teampulse.local", "employee123")
        auth = {"Authorization": f"Bearer {token}"}

        summary = c.get(f"{API}/me/summary", headers=auth)
        assert summary.status_code == 200
        assert summary.json()["data"]["user"]["email"] == "employee@teampulse.local"
        assert "today" in summary.json()["data"]

        # Send one batch as the agent would, then check the employee can see it.
        item = {"session_uuid": None, "active_seconds": 30, "idle_seconds": 0, "foreground_app": "Code.exe"}
        sent = {"batch_uuid": "batch-audit", "clock_skew_seconds": 0,
                "items": [{"uuid": "item-audit", "kind": "activity", "payload": item}]}
        assert c.post(f"{API}/sync/batch", json=sent, headers=auth).status_code == 200

        reqs = c.get(f"{API}/me/requests", headers=auth).json()["data"]
        sync_bodies = [r["body"] for r in reqs if r["path"] == f"{API}/sync/batch"]
        assert any(b["batch_uuid"] == "batch-audit" for b in sync_bodies)

        # Login credentials are never written to the log.
        assert not any("employee123" in str(r["body"]) for r in reqs)
        assert any(r["path"] == f"{API}/auth/login" and r["body"] == "[not recorded: contains credentials]" for r in reqs)

        # Records and sessions the app sent are visible to the employee.
        events = c.get(f"{API}/me/events", headers=auth).json()["data"]
        assert any(e["kind"] == "activity" and e["payload"]["foreground_app"] == "Code.exe" for e in events)
        assert isinstance(c.get(f"{API}/me/sessions", headers=auth).json()["data"], list)

        # The employee page is served, and admin-only routes stay closed to employees.
        assert c.get("/me").status_code == 200
        assert c.get(f"{API}/admin/overview", headers=auth).status_code == 403


def test_responses_match_original_client_shapes():
    """The original agent reads response["data"] as a map and may use other field names."""
    with TestClient(app) as c:
        token = _login(c, "employee@teampulse.local", "employee123")
        auth = {"Authorization": f"Bearer {token}"}

        reg = c.post(f"{API}/devices/register", json={"hardware_id": "hw-1", "name": "PC", "platform": "windows"}, headers=auth).json()
        assert isinstance(reg["data"], dict)
        assert reg["data"]["device_token"] and reg["data"]["device"]["device_uuid"] == reg["data"]["device_uuid"]
        dh = {"Authorization": f"Bearer {reg['data']['device_token']}"}

        for path in ("/devices/config", "/tracking-policy"):
            body = c.get(f"{API}{path}", headers=dh).json()
            assert isinstance(body["data"], dict), path

        pol = c.get(f"{API}/tracking-policy", headers=dh).json()["data"]
        assert pol["policy"]["policy_version_id"] == pol["policy_version_id"]
        c.post(f"{API}/tracking-policy/acknowledge", json={"policy_version_id": pol["policy_version_id"]}, headers=dh)
        assert c.get(f"{API}/tracking-policy", headers=dh).json()["data"]["requires_acknowledgment"] is False

        # Clock-in without a policy version is accepted once the policy is acknowledged.
        s = c.post(f"{API}/work-sessions/start", json={}, headers=dh).json()["data"]
        assert s["session"]["session_uuid"] == s["session_uuid"] == s["uuid"]

        # Original-style sync items: event_uuid/type with the fields at the top level.
        batch = {"batch_uuid": "orig-1", "items": [
            {"event_uuid": "ev-1", "type": "activity", "session_uuid": s["uuid"], "active_seconds": 45},
        ]}
        assert c.post(f"{API}/sync/batch", json=batch, headers=dh).json()["data"]["accepted"] == 1
        ev = c.get(f"{API}/me/events", headers=dh).json()["data"]
        assert any(e["kind"] == "activity" and e["payload"].get("active_seconds") == 45 for e in ev)


def test_live_style_routes_tasks_and_breaks():
    with TestClient(app) as c:
        token = _login(c, "employee@teampulse.local", "employee123")
        auth = {"Authorization": f"Bearer {token}"}

        # /auth/me like the live server; /me does not exist there.
        me = c.get(f"{API}/auth/me", headers=auth).json()["data"]["employee"]
        assert me["email"] == "employee@teampulse.local" and me["full_name"] and me["employee_code"]
        assert c.get(f"{API}/me", headers=auth).status_code == 404
        assert c.post(f"{API}/admin/tasks", json={"title": "x"}, headers=auth).status_code in (404, 405)

        # Paginated list shape: top-level data/links/meta, not wrapped twice.
        page = c.get(f"{API}/tasks", headers=auth).json()
        assert set(page) == {"data", "links", "meta"}
        tasks = page["data"]
        assert len(tasks) >= 3 and {"id", "title"} <= set(tasks[0])
        assert set(c.get(f"{API}/projects", headers=auth).json()) == {"data", "links", "meta"}

        pid = c.get(f"{API}/tracking-policy", headers=auth).json()["data"]["policy_version_id"]
        c.post(f"{API}/tracking-policy/acknowledge", json={"policy_version_id": pid}, headers=auth)
        cur = c.get(f"{API}/work-sessions/current", headers=auth)
        if cur.status_code == 200:
            sid = cur.json()["data"]["session_uuid"]
        else:
            sid = c.post(f"{API}/work-sessions/start", json={"policy_version_id": pid, "task_id": tasks[1]["id"]},
                         headers=auth).json()["data"]["session_uuid"]

        def current():
            return c.get(f"{API}/work-sessions/current", headers=auth).json()["data"]

        assert c.post(f"{API}/work-sessions/{sid}/break", json={"reason": "prayer"}, headers=auth).status_code == 200
        assert current()["session_status"] == "on_break" and current()["break_type"] == "prayer"

        assert c.post(f"{API}/work-sessions/{sid}/resume", headers=auth).status_code == 200
        assert current()["session_status"] == "working" and current()["break_type"] is None

        assert c.post(f"{API}/work-sessions/{sid}/pause", headers=auth).status_code == 200
        assert current()["user_paused"] is True
        c.post(f"{API}/work-sessions/{sid}/resume", headers=auth)

        # Unknown break reasons fall back to a short break.
        c.post(f"{API}/work-sessions/{sid}/break", json={"reason": "nap"}, headers=auth)
        assert current()["break_type"] == "short"

        assert c.post(f"{API}/work-sessions/{sid}/stop", json={}, headers=auth).status_code == 200
        assert c.get(f"{API}/work-sessions/current", headers=auth).status_code == 404
        assert c.post(f"{API}/work-sessions/{sid}/resume", headers=auth).status_code == 404
