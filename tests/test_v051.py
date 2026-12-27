"""Tests for Package Buddy Redux v0.5.1 bug fixes and reliability/polish upgrades."""
from __future__ import annotations

import json
import sqlite3
import tempfile
import threading
import time

from sqlalchemy import select

from app import __version__, db, tracking
from app.api import auth as auth_api
from app.models import Package, Shipment


def test_version_is_051(client):
    r = client.get("/api/v1/health")
    assert r.status_code == 200
    assert r.json()["version"] == "0.5.1"
    assert __version__ == "0.5.1"


def test_rate_limiter_prefers_cf_connecting_ip_over_xff(client, make_user):
    make_user("cfuser", "cf-pass-12345")
    # Spoofing a different X-Forwarded-For on every request must NOT bypass the IP limit
    # when CF-Connecting-IP identifies the real client.
    for i in range(auth_api._IP_MAX_FAILS):
        r = client.post(
            "/api/v1/auth/login",
            json={"username": f"nobody-{i}", "password": "wrong-password"},
            headers={"CF-Connecting-IP": "203.0.113.55", "X-Forwarded-For": f"198.51.100.{i + 1}"},
        )
        assert r.status_code == 401
    # Next request from the same CF-Connecting-IP with yet another spoofed XFF is 429
    r = client.post(
        "/api/v1/auth/login",
        json={"username": "cfuser", "password": "cf-pass-12345"},
        headers={"CF-Connecting-IP": "203.0.113.55", "X-Forwarded-For": "198.51.100.250"},
    )
    assert r.status_code == 429
    # A different CF-Connecting-IP can still log in cleanly
    r = client.post(
        "/api/v1/auth/login",
        json={"username": "cfuser", "password": "cf-pass-12345"},
        headers={"CF-Connecting-IP": "203.0.113.99", "X-Forwarded-For": "198.51.100.250"},
    )
    assert r.status_code == 200


def test_rate_limiter_evicts_expired_and_resets_stale_strikes(monkeypatch):
    auth_api.reset_rate_limits()
    now = 1000.0
    monkeypatch.setattr(time, "monotonic", lambda: now)

    # Trigger a lockout for user + IP
    for _ in range(auth_api._USER_MAX_FAILS):
        auth_api._record_failure("192.0.2.10", "staleuser")
    assert "staleuser" in auth_api._user_limits
    assert auth_api._user_limits["staleuser"]["strikes"] == 1

    # Advance past lockout + full window -> cleanup evicts expired entries
    now += auth_api._LOCKOUT_STEPS[0] + auth_api._WINDOW_SECONDS + 10
    with auth_api._rl_lock:
        auth_api._cleanup_buckets(now, force=True)
    assert "staleuser" not in auth_api._user_limits
    assert "192.0.2.10" not in auth_api._ip_limits

    # Verify stale strike reset even without prior cleanup
    auth_api._user_limits["strikeuser"] = {
        "fails": [],
        "lock_until": now - 10,
        "strikes": 3,
        "last_seen": now - auth_api._WINDOW_SECONDS - 5,
    }
    auth_api._record_failure("192.0.2.20", "strikeuser")
    assert auth_api._user_limits["strikeuser"]["strikes"] == 0


def test_edit_carrier_clears_rejection_error_for_retry(client, fake, make_user):
    h = make_user("caruser", "car-pass-12345")
    num = "1Z999AA10123456784"
    # Register with a policy-blocked carrier (21051 = USPS) so 17TRACK rejects it
    r = client.post("/api/v1/packages", json={"tracking_number": num, "carrier": 21051, "track": True}, headers=h)
    assert r.status_code == 201
    pid = r.json()["package"]["id"]

    with db.session_scope() as s:
        sh = s.scalar(select(Shipment).where(Shipment.number == num))
        assert sh is not None and not sh.registered
        assert sh.register_error is not None
        assert sh.register_error_code is not None
        assert sh.last_register_attempt_at is not None

    # Edit carrier on the unregistered package to a supported carrier -> rejection state must clear
    r = client.patch(f"/api/v1/packages/{pid}", json={"carrier": 100003}, headers=h)
    assert r.status_code == 200
    body = r.json()
    assert body["carrier_code"] == 100003
    assert body["state"] == "pending"
    assert body["note"] is None

    with db.session_scope() as s:
        sh = s.scalar(select(Shipment).where(Shipment.number == num))
        assert sh.carrier_code == 100003
        assert sh.carrier_name == body["carrier_name"]
        assert sh.register_error is None
        assert sh.register_error_code is None
        assert sh.last_register_attempt_at is None
        assert sh.state == "pending"

    # Now run poll_once -> should retry and register cleanly with the new carrier
    with db.session_scope() as s:
        res = tracking.poll_once(s)
        assert "registered" in res["registered"]
    with db.session_scope() as s:
        sh = s.scalar(select(Shipment).where(Shipment.number == num))
        assert sh.registered is True


def test_admin_sqlite_online_backup(client, admin_h, make_user):
    h = make_user("bkpuser", "bkp-pass-12345")
    client.post("/api/v1/packages", json={"tracking_number": "BACKUPTEST12345", "track": False}, headers=h)

    # Non-admin is forbidden
    r_non = client.get("/api/v1/admin/backup", headers=h)
    assert r_non.status_code == 403

    # Admin downloads a valid SQLite snapshot containing the live data
    r = client.get("/api/v1/admin/backup", headers=admin_h)
    assert r.status_code == 200
    assert r.content.startswith(b"SQLite format 3\x00")
    assert "packagebuddy-backup-" in r.headers.get("content-disposition", "")

    with tempfile.NamedTemporaryFile(suffix=".sqlite3") as f:
        f.write(r.content)
        f.flush()
        con = sqlite3.connect(f.name)
        try:
            nums = [row[0] for row in con.execute("SELECT tracking_number FROM packages").fetchall()]
            assert "BACKUPTEST12345" in nums
        finally:
            con.close()


def test_recovery_code_requires_current_password(client, make_user):
    h = make_user("recuser", "rec-pass-12345")
    # Missing body -> 422
    assert client.post("/api/v1/me/recovery-code", headers=h).status_code == 422
    # Wrong current password -> 400
    r_bad = client.post("/api/v1/me/recovery-code", json={"current_password": "wrong-password"}, headers=h)
    assert r_bad.status_code == 400
    # Correct current password -> 200
    r_ok = client.post("/api/v1/me/recovery-code", json={"current_password": "rec-pass-12345"}, headers=h)
    assert r_ok.status_code == 200
    assert len(r_ok.json()["recovery_code"]) == 19


def test_importer_returns_only_new_ids_and_preserves_timestamps(client, make_user):
    h = make_user("impuser", "imp-pass-12345")
    export_1 = {
        "format": "packagebuddy-server-export",
        "version": 1,
        "packages": [
            {
                "tracking_number": "IMP0000000001",
                "description": "Old archived box",
                "direction": "receiving",
                "archived": True,
                "state": "delivered",
                "created_at": "2025-03-10T12:34:56+00:00",
                "archived_at": "2025-03-15T18:00:00+00:00",
                "events": [],
            }
        ],
    }
    r1 = client.post("/api/v1/import", files={"file": ("b1.json", json.dumps(export_1).encode(), "application/json")}, headers=h)
    assert r1.status_code == 200
    j1 = r1.json()
    assert j1["imported"] == 1
    assert len(j1["package_ids"]) == 1
    first_id = j1["package_ids"][0]

    # Verify timestamps were preserved
    p1 = client.get(f"/api/v1/packages/{first_id}", headers=h).json()
    assert p1["created_at"].startswith("2025-03-10T12:34:56")
    assert p1["archived_at"].startswith("2025-03-15T18:00:00")

    # Second import with a second package -> package_ids should contain ONLY the newly imported ID
    export_2 = {
        "format": "packagebuddy-server-export",
        "version": 1,
        "packages": [
            export_1["packages"][0],  # duplicate
            {
                "tracking_number": "IMP0000000002",
                "description": "Second box",
                "direction": "receiving",
                "archived": False,
                "state": "in_transit",
                "created_at": "2025-04-01T08:00:00Z",
                "events": [],
            },
        ],
    }
    r2 = client.post("/api/v1/import", files={"file": ("b2.json", json.dumps(export_2).encode(), "application/json")}, headers=h)
    assert r2.status_code == 200
    j2 = r2.json()
    assert j2["imported"] == 1
    assert j2["skipped_duplicates"] == 1
    assert len(j2["package_ids"]) == 1
    assert j2["package_ids"][0] != first_id


def test_poller_stop_joins_thread():
    p = tracking.Poller(interval_minutes=60)
    started = threading.Event()
    finished = threading.Event()

    def _fake_run():
        started.set()
        p._halt.wait(5)
        time.sleep(0.05)
        finished.set()

    p.run = _fake_run  # type: ignore[method-assign]
    p.start()
    assert started.wait(timeout=2)
    p.stop()
    assert finished.is_set()
    assert not p.is_alive()
