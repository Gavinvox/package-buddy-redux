"""Tests for Package Buddy Redux v0.5.0 fixes, security upgrades, and features."""
from __future__ import annotations

import json
import sqlite3
from datetime import datetime, timedelta, timezone

from conftest import login
from fake17 import event, track_info
from fastapi.testclient import TestClient
from sqlalchemy import select

from app import config, db, runtime, tracking
from app.api import auth as auth_api
from app.main import create_app
from app.models import ApiToken, ChangeLog, Package, Shipment, User
from app.reset_password import reset_user_password
from app.security import hash_password, issue_token


def test_auto_archive_zero_never_archives(client, admin_h, fake):
    # Set auto_archive_days = 0 (UI says: 0 = never move them automatically)
    r = client.patch("/api/v1/admin/settings", json={"auto_archive_days": 0}, headers=admin_h)
    assert r.status_code == 200 and r.json()["auto_archive_days"] == 0

    fake.infos["1Z999AA10123456784"] = track_info(
        "1Z999AA10123456784", 100002, status="Delivered", sub="Delivered_Other",
        delivered=(datetime.now(timezone.utc) - timedelta(days=30)).isoformat(),
    )
    r = client.post("/api/v1/packages", json={"tracking_number": "1Z999AA10123456784"}, headers=admin_h)
    assert r.status_code == 201
    pid = r.json()["package"]["id"]

    # Run poll: package must stay active when auto_archive_days == 0
    r = client.post("/api/v1/admin/poll-now", headers=admin_h)
    assert r.status_code == 200 and r.json()["auto_archived"] == 0
    p = client.get(f"/api/v1/packages/{pid}", headers=admin_h).json()
    assert p["archived"] is False

    # Now set auto_archive_days = 7: should archive immediately on next poll
    client.patch("/api/v1/admin/settings", json={"auto_archive_days": 7}, headers=admin_h)
    r = client.post("/api/v1/admin/poll-now", headers=admin_h)
    assert r.status_code == 200 and r.json()["auto_archived"] == 1
    p = client.get(f"/api/v1/packages/{pid}", headers=admin_h).json()
    assert p["archived"] is True


def test_surface_last_error_and_retry_transient_rejections(client, admin_h, fake):
    r = client.post("/api/v1/packages", json={"tracking_number": "TEMP12345678"}, headers=admin_h)
    assert r.status_code == 201
    pid = r.json()["package"]["id"]
    r2 = client.post("/api/v1/packages", json={"tracking_number": "BADFORMAT999"}, headers=admin_h)
    assert r2.status_code == 201

    # Simulate transient rejection (-18019911) vs permanent format rejection (-18019904) 3 hours ago
    with db.session_scope() as d:
        old = datetime.now(timezone.utc) - timedelta(hours=3)
        sh1 = d.scalar(select(Shipment).where(Shipment.number == "TEMP12345678"))
        sh1.registered = False
        sh1.register_error = "17TRACK error -18019911: Temporary failure"
        sh1.register_error_code = -18019911
        sh1.last_register_attempt_at = old
        sh1.last_error = "17TRACK temporary outage"

        sh2 = d.scalar(select(Shipment).where(Shipment.number == "BADFORMAT999"))
        sh2.registered = False
        sh2.register_error = "17TRACK error -18019904: Invalid format"
        sh2.register_error_code = -18019904
        sh2.last_register_attempt_at = old

    # Package API should expose last_error
    pkg_json = client.get(f"/api/v1/packages/{pid}", headers=admin_h).json()
    assert pkg_json["last_error"] == "17TRACK temporary outage"

    # _needs_registration retries transient -18019911 after 2h, skips permanent -18019904
    with db.session_scope() as d:
        needs = [s.number for s in tracking._needs_registration(d)]
        assert "TEMP12345678" in needs
        assert "BADFORMAT999" not in needs


def test_login_rate_limiting_and_xff(client):
    # 5 bad passwords for the same user should trigger 429 with Retry-After
    for i in range(5):
        r = client.post("/api/v1/auth/login",
                        json={"username": "admin", "password": f"wrong-{i}"},
                        headers={"X-Forwarded-For": "203.0.113.10"})
        assert r.status_code == 401
    r = client.post("/api/v1/auth/login",
                    json={"username": "admin", "password": "admin-pass-123"},
                    headers={"X-Forwarded-For": "203.0.113.10"})
    assert r.status_code == 429
    assert int(r.headers["Retry-After"]) >= 1

    # Reset and verify successful login clears failure counter
    auth_api.reset_rate_limits()
    for i in range(3):
        r = client.post("/api/v1/auth/login", json={"username": "admin", "password": "wrong"})
        assert r.status_code == 401
    r = client.post("/api/v1/auth/login", json={"username": "admin", "password": "admin-pass-123"})
    assert r.status_code == 200


def test_password_change_and_admin_reset_revoke_all_tokens(client, admin_h, make_user):
    alice_h1 = make_user("alice", "alice-pass-123")
    alice_h2 = login(client, "alice", "alice-pass-123")
    # Also create an API token for Alice
    api_tok = client.post("/api/v1/tokens", json={"name": "Mira"}, headers=alice_h1).json()["token"]
    api_h = {"Authorization": f"Bearer {api_tok}"}
    assert client.get("/api/v1/me", headers=api_h).status_code == 200

    # Alice changes her own password using h1: h2 AND api_h must be revoked, h1 stays valid
    r = client.post("/api/v1/me/password",
                    json={"current_password": "alice-pass-123", "new_password": "alice-new-456"},
                    headers=alice_h1)
    assert r.status_code == 204
    assert client.get("/api/v1/me", headers=alice_h1).status_code == 200
    assert client.get("/api/v1/me", headers=alice_h2).status_code == 401
    assert client.get("/api/v1/me", headers=api_h).status_code == 401

    # Admin resets Alice's password via patch_user: h1 must now ALSO be revoked
    users = client.get("/api/v1/admin/users", headers=admin_h).json()
    alice_id = next(u["id"] for u in users if u["username"] == "alice")
    r = client.patch(f"/api/v1/admin/users/{alice_id}", json={"password": "alice-admin-789"}, headers=admin_h)
    assert r.status_code == 200
    assert client.get("/api/v1/me", headers=alice_h1).status_code == 401


def test_recovery_code_and_cli_reset(client, admin_h, make_user):
    bob_h = make_user("bob", "bob-pass-123")
    assert client.get("/api/v1/me", headers=bob_h).json()["has_recovery_code"] is False

    # Generate recovery code
    r = client.post("/api/v1/me/recovery-code", json={"current_password": "bob-pass-123"}, headers=bob_h)
    assert r.status_code == 200
    code = r.json()["recovery_code"]
    assert len(code.replace("-", "")) == 16
    assert client.get("/api/v1/me", headers=bob_h).json()["has_recovery_code"] is True

    # Recover using lowercase without dashes
    r = client.post("/api/v1/auth/recover", json={
        "username": "bob",
        "recovery_code": code.replace("-", "").lower(),
        "new_password": "bob-recovered-999",
    })
    assert r.status_code == 204

    # Old session is revoked
    assert client.get("/api/v1/me", headers=bob_h).status_code == 401
    # Code cannot be reused
    r = client.post("/api/v1/auth/recover", json={
        "username": "bob", "recovery_code": code, "new_password": "bob-again-000",
    })
    assert r.status_code == 401

    # Can log in with new password
    bob_h2 = login(client, "bob", "bob-recovered-999")
    assert client.get("/api/v1/me", headers=bob_h2).json()["has_recovery_code"] is False

    # CLI helper resets password and revokes sessions
    revoked = reset_user_password("bob", "bob-cli-reset-1")
    assert revoked >= 1
    assert client.get("/api/v1/me", headers=bob_h2).status_code == 401
    bob_h3 = login(client, "bob", "bob-cli-reset-1")
    assert client.get("/api/v1/me", headers=bob_h3).status_code == 200


def test_maintenance_cleanup_and_security_headers(client, admin_h):
    # Check security headers on API & root
    for path in ("/api/v1/health", "/"):
        r = client.get(path)
        assert r.status_code == 200
        assert r.headers["X-Content-Type-Options"] == "nosniff"
        assert r.headers["X-Frame-Options"] == "DENY"
        assert r.headers["Referrer-Policy"] == "no-referrer"
        assert "frame-ancestors 'none'" in r.headers["Content-Security-Policy"]

    # Insert an expired token, a valid token, an old change log (>90d), and a recent change log
    with db.session_scope() as d:
        u = d.scalar(select(User).where(User.username == "admin"))
        now = datetime.now(timezone.utc)
        d.add(ApiToken(user_id=u.id, kind="session", name="old", token_hash="a" * 64,
                       prefix="pb_s_old", expires_at=now - timedelta(days=1)))
        d.add(ChangeLog(user_id=u.id, tracking_number="OLD1", kind="status", message="old",
                        created_at=now - timedelta(days=100)))
        d.add(ChangeLog(user_id=u.id, tracking_number="NEW1", kind="status", message="new",
                        created_at=now - timedelta(days=5)))

    with db.session_scope() as d:
        res = tracking.cleanup_maintenance(d)
        assert res["expired_tokens_deleted"] == 1
        assert res["old_changes_deleted"] == 1
        remaining = [c.tracking_number for c in d.scalars(select(ChangeLog)).all()]
        assert "NEW1" in remaining and "OLD1" not in remaining


def test_redux_json_export_and_restore(client, admin_h, make_user, fake):
    fake.infos["1Z999AA10123456784"] = track_info(
        "1Z999AA10123456784", 100002, status="InTransit",
        events=[event("2026-12-25T10:00:00Z", "Arrived at facility", "Dallas", "TX")],
    )
    r = client.post("/api/v1/packages", json={
        "tracking_number": "1Z999AA10123456784", "description": "Keyboard", "direction": "receiving",
    }, headers=admin_h)
    assert r.status_code == 201
    r = client.post("/api/v1/packages", json={
        "tracking_number": "999988887777", "description": "Gift", "direction": "sending", "track": False,
    }, headers=admin_h)
    assert r.status_code == 201

    exp = client.get("/api/v1/export", headers=admin_h)
    assert exp.status_code == 200
    payload = exp.content

    # Restore into a fresh user
    carol_h = make_user("carol", "carol-pass-123")
    r = client.post("/api/v1/import",
                    files={"file": ("backup.json", payload, "application/json")},
                    headers=carol_h)
    assert r.status_code == 200, r.text
    rep = r.json()
    assert rep["file_type"] == "Package Buddy Redux JSON backup"
    assert rep["imported"] == 2
    assert rep["skipped_duplicates"] == 0

    pkgs = client.get("/api/v1/packages?view=all", headers=carol_h).json()
    by_num = {p["tracking_number"]: p for p in pkgs}
    assert by_num["1Z999AA10123456784"]["description"] == "Keyboard"
    assert by_num["999988887777"]["direction"] == "sending"

    # Re-importing same file skips duplicates
    r2 = client.post("/api/v1/import",
                     files={"file": ("backup.json", payload, "application/json")},
                     headers=carol_h)
    assert r2.status_code == 200
    assert r2.json()["imported"] == 0
    assert r2.json()["skipped_duplicates"] == 2


def test_refresh_cooldown_feedback(env, fake, monkeypatch):
    monkeypatch.setenv("REFRESH_COOLDOWN_SECONDS", "60")
    config.reload_settings()
    tracking.set_client(fake)
    app = create_app(start_poller=False)
    with TestClient(app) as c:
        h = login(c)
        r = c.post("/api/v1/packages", json={"tracking_number": "1Z999AA10123456784"}, headers=h)
        assert r.status_code == 201
        pid = r.json()["package"]["id"]

        # Immediate refresh_all should report skipped_recent=1 and retry_after_seconds > 0
        ra = c.post("/api/v1/packages/refresh", headers=h)
        assert ra.status_code == 200
        j = ra.json()
        assert j["checked"] == 0 and j["skipped_recent"] == 1 and j["retry_after_seconds"] >= 1

        # Immediate single-package refresh should include refresh_skipped_seconds & header
        ro = c.post(f"/api/v1/packages/{pid}/refresh", headers=h)
        assert ro.status_code == 200
        assert ro.json()["refresh_skipped_seconds"] >= 1
        assert int(ro.headers["X-Refresh-Cooldown"]) >= 1
    tracking.set_client(None)


def test_sqlite_v041_to_v050_migration(tmp_path, monkeypatch, fake):
    """Build an authentic v0.4.1 schema DB (no recovery_code_hash, user_version=0),
    populate it, start v0.5.0, and verify migration + data preservation."""
    db_file = tmp_path / "packagebuddy.sqlite3"
    con = sqlite3.connect(db_file)
    try:
        con.executescript("""
            CREATE TABLE users (
                id INTEGER PRIMARY KEY,
                username VARCHAR(64) UNIQUE,
                password_hash VARCHAR(255),
                is_admin BOOLEAN,
                monthly_new_limit INTEGER,
                created_at DATETIME
            );
            CREATE TABLE api_tokens (
                id INTEGER PRIMARY KEY,
                user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
                name VARCHAR(100),
                kind VARCHAR(16),
                token_hash VARCHAR(64) UNIQUE,
                prefix VARCHAR(12),
                created_at DATETIME,
                last_used_at DATETIME,
                expires_at DATETIME
            );
            CREATE TABLE shipments (
                id INTEGER PRIMARY KEY,
                number VARCHAR(64) UNIQUE,
                carrier_code INTEGER,
                registered BOOLEAN,
                registered_at DATETIME,
                registered_by_user_id INTEGER,
                used_quota BOOLEAN,
                register_error TEXT,
                register_error_code INTEGER,
                last_register_attempt_at DATETIME,
                tracking_stopped BOOLEAN,
                retracked BOOLEAN,
                last_polled_at DATETIME,
                last_error TEXT,
                state VARCHAR(32),
                status_text TEXT,
                sub_status VARCHAR(64),
                carrier_name VARCHAR(128),
                eta VARCHAR(64),
                last_location TEXT,
                last_event_time VARCHAR(40),
                delivered_at VARCHAR(40),
                days_in_transit INTEGER,
                events_json TEXT,
                events_hash VARCHAR(64),
                created_at DATETIME,
                updated_at DATETIME
            );
            CREATE TABLE packages (
                id INTEGER PRIMARY KEY,
                user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
                shipment_id INTEGER REFERENCES shipments(id) ON DELETE SET NULL,
                tracking_number VARCHAR(64),
                carrier_code INTEGER,
                description TEXT,
                direction VARCHAR(10),
                archived BOOLEAN,
                archived_at DATETIME,
                tracking_mode VARCHAR(24),
                source VARCHAR(24),
                state VARCHAR(32),
                status_text TEXT,
                status_code INTEGER,
                carrier_name VARCHAR(128),
                eta VARCHAR(64),
                last_location TEXT,
                last_event_time VARCHAR(40),
                delivered_at VARCHAR(40),
                days_in_transit INTEGER,
                events_json TEXT,
                note TEXT,
                created_at DATETIME,
                updated_at DATETIME,
                UNIQUE(user_id, tracking_number)
            );
            CREATE TABLE change_log (
                id INTEGER PRIMARY KEY,
                user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
                package_id INTEGER REFERENCES packages(id) ON DELETE SET NULL,
                tracking_number VARCHAR(64),
                kind VARCHAR(24),
                old_state VARCHAR(32),
                new_state VARCHAR(32),
                message TEXT,
                notified BOOLEAN,
                created_at DATETIME
            );
            CREATE TABLE registration_log (
                id INTEGER PRIMARY KEY,
                user_id INTEGER,
                number VARCHAR(64),
                carrier_code INTEGER,
                result VARCHAR(24),
                used_quota BOOLEAN,
                message TEXT,
                created_at DATETIME
            );
            CREATE TABLE settings (
                key VARCHAR(64) PRIMARY KEY,
                value TEXT
            );
        """)
        now = datetime.now(timezone.utc).isoformat()
        con.execute(
            "INSERT INTO users (id, username, password_hash, is_admin, created_at) VALUES (1, 'legacyuser', ?, 1, ?)",
            (hash_password("legacy-pass-123"), now),
        )
        con.execute(
            """INSERT INTO packages (id, user_id, tracking_number, description, direction, archived,
               tracking_mode, source, state, status_code, events_json, created_at, updated_at)
               VALUES (1, 1, 'MIGRATE12345', 'Old package', 'receiving', 0, 'not_tracked', 'manual',
                       'in_transit', 1, '[]', ?, ?)""",
            (now, now),
        )
        con.commit()
        assert con.execute("PRAGMA user_version").fetchone()[0] == 0
    finally:
        con.close()

    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    monkeypatch.setenv("TRACK17_API_KEY", "test-key-not-real")
    monkeypatch.setenv("ENABLE_POLLER", "false")
    monkeypatch.setenv("WEB_DIR", str(tmp_path / "no-web"))
    auth_api.reset_rate_limits()
    config.reload_settings()
    tracking.set_client(fake)

    app = create_app(start_poller=False)
    with TestClient(app) as c:
        # Verify user_version upgraded to 1
        con2 = sqlite3.connect(db_file)
        try:
            assert con2.execute("PRAGMA user_version").fetchone()[0] == 1
        finally:
            con2.close()

        # Verify legacy user can log in, see preserved package, and use recovery code
        h = login(c, "legacyuser", "legacy-pass-123")
        pkgs = c.get("/api/v1/packages", headers=h).json()
        assert len(pkgs) == 1 and pkgs[0]["tracking_number"] == "MIGRATE12345"
        rc = c.post("/api/v1/me/recovery-code", json={"current_password": "legacy-pass-123"}, headers=h)
        assert rc.status_code == 200 and len(rc.json()["recovery_code"]) == 19
    tracking.set_client(None)
