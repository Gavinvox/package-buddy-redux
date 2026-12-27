from __future__ import annotations

import secrets
import threading
import time
from collections import defaultdict

from fastapi import APIRouter, Depends, HTTPException, Request, status
from sqlalchemy import delete, func, select
from sqlalchemy.orm import Session

from .. import config, runtime, tracking
from ..db import get_db
from ..models import ApiToken, Package, User
from ..security import hash_password, issue_token, verify_password
from .deps import current_token, current_user
from .schemas import (LoginIn, NewApiToken, PasswordChange, RecoverPasswordIn, RecoveryCodeOut,
                      RecoveryCodeRequest, SignupIn, TokenInfo, TokenOut, UserOut)

router = APIRouter(tags=["auth"])

# ------------------------------------------------------------------ rate limiting

_rl_lock = threading.Lock()
_WINDOW_SECONDS = 15 * 60
_USER_MAX_FAILS = 5
_IP_MAX_FAILS = 15
_LOCKOUT_STEPS = (60, 120, 300, 900)  # progressive backoff seconds

_MAX_BUCKETS = 10_000
_CLEANUP_INTERVAL = 60.0
_last_cleanup = 0.0

# key -> {"fails": [monotonic_ts, ...], "lock_until": float, "strikes": int, "last_seen": float}
_ip_limits: dict[str, dict] = defaultdict(lambda: {"fails": [], "lock_until": 0.0, "strikes": 0, "last_seen": 0.0})
_user_limits: dict[str, dict] = defaultdict(lambda: {"fails": [], "lock_until": 0.0, "strikes": 0, "last_seen": 0.0})


def reset_rate_limits() -> None:
    """Clear in-memory rate-limit state (used by tests)."""
    global _last_cleanup
    with _rl_lock:
        _ip_limits.clear()
        _user_limits.clear()
        _last_cleanup = 0.0


def _client_ip(request: Request) -> str:
    # Prefer Cloudflare's authoritative header over X-Forwarded-For to prevent header spoofing.
    cf = request.headers.get("cf-connecting-ip") or ""
    if cf.strip():
        return cf.strip()
    xff = request.headers.get("x-forwarded-for") or ""
    if xff:
        first = xff.split(",")[0].strip()
        if first:
            return first
    return request.client.host if request.client else "unknown"


def _prune(entry: dict, now: float) -> None:
    cutoff = now - _WINDOW_SECONDS
    entry["fails"] = [t for t in entry["fails"] if t >= cutoff]


def _cleanup_buckets(now: float, *, force: bool = False) -> None:
    """Evict expired entries and cap dict sizes so memory stays bounded. Caller holds _rl_lock."""
    global _last_cleanup
    if not force and (now - _last_cleanup) < _CLEANUP_INTERVAL:
        if len(_ip_limits) <= _MAX_BUCKETS and len(_user_limits) <= _MAX_BUCKETS:
            return
    _last_cleanup = now
    for bucket in (_ip_limits, _user_limits):
        stale = []
        for k, e in bucket.items():
            _prune(e, now)
            last_seen = e.get("last_seen", 0.0)
            lock_expired = e["lock_until"] <= now
            if lock_expired and not e["fails"] and (now - last_seen) >= _WINDOW_SECONDS:
                stale.append(k)
        for k in stale:
            bucket.pop(k, None)
        if len(bucket) > _MAX_BUCKETS:
            overflow = len(bucket) - _MAX_BUCKETS
            oldest = sorted(bucket.items(), key=lambda kv: kv[1].get("last_seen", 0.0))[:overflow]
            for k, _ in oldest:
                bucket.pop(k, None)


def _check_rate_limit(ip: str, username: str) -> None:
    now = time.monotonic()
    ukey = username.strip().lower()
    with _rl_lock:
        _cleanup_buckets(now)
        wait = 0.0
        for bucket, key in ((_ip_limits, ip), (_user_limits, ukey)):
            if not key:
                continue
            e = bucket.get(key)
            if e and e["lock_until"] > now:
                wait = max(wait, e["lock_until"] - now)
        if wait > 0:
            retry_after = max(1, int(wait + 0.999))
            raise HTTPException(
                status.HTTP_429_TOO_MANY_REQUESTS,
                f"Too many failed attempts. Try again in {retry_after} second(s).",
                headers={"Retry-After": str(retry_after)},
            )


def _record_failure(ip: str, username: str) -> None:
    now = time.monotonic()
    ukey = username.strip().lower()
    with _rl_lock:
        _cleanup_buckets(now)
        for bucket, key, limit in ((_ip_limits, ip, _IP_MAX_FAILS), (_user_limits, ukey, _USER_MAX_FAILS)):
            if not key:
                continue
            e = bucket[key]
            # Reset stale progressive strikes after a full quiet window past lockout expiry.
            if e["lock_until"] <= now and e.get("last_seen", 0.0) > 0 and (now - e["last_seen"]) >= _WINDOW_SECONDS:
                e["strikes"] = 0
                e["lock_until"] = 0.0
            _prune(e, now)
            e["last_seen"] = now
            e["fails"].append(now)
            if len(e["fails"]) >= limit:
                step = _LOCKOUT_STEPS[min(e["strikes"], len(_LOCKOUT_STEPS) - 1)]
                e["lock_until"] = now + step
                e["strikes"] += 1
                e["fails"].clear()


def _record_success(username: str) -> None:
    ukey = username.strip().lower()
    if not ukey:
        return
    with _rl_lock:
        _user_limits.pop(ukey, None)


# ------------------------------------------------------------------ recovery codes

_CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"  # no 0/O/1/I


def _generate_recovery_code() -> str:
    raw = "".join(secrets.choice(_CODE_ALPHABET) for _ in range(16))
    return f"{raw[0:4]}-{raw[4:8]}-{raw[8:12]}-{raw[12:16]}"


def _normalize_recovery_code(code: str) -> str:
    return "".join(ch for ch in code.upper() if ch.isalnum())


# ------------------------------------------------------------------ routes

def user_out(db: Session, u: User) -> UserOut:
    return UserOut(id=u.id, username=u.username, is_admin=u.is_admin, monthly_new_limit=u.monthly_new_limit,
                   created_at=u.created_at, new_numbers_this_month=tracking.month_usage(db, u.id),
                   package_count=db.scalar(select(func.count(Package.id)).where(Package.user_id == u.id)) or 0,
                   has_recovery_code=bool(u.recovery_code_hash))


@router.post("/auth/login", response_model=TokenOut, summary="Log in and get a session token")
def login(body: LoginIn, request: Request, db: Session = Depends(get_db)):
    ip = _client_ip(request)
    _check_rate_limit(ip, body.username)
    u = db.scalar(select(User).where(func.lower(User.username) == body.username.strip().lower()))
    if not u or not verify_password(body.password, u.password_hash):
        _record_failure(ip, body.username)
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Wrong username or password")
    _record_success(body.username)
    raw, row = issue_token(db, u, "session", body.device_name or "session", days=config.settings.session_days)
    return TokenOut(token=raw, id=row.id, kind=row.kind, name=row.name, expires_at=row.expires_at)


@router.post("/auth/recover", status_code=204, summary="Reset a forgotten password using a one-time recovery code")
def recover_password(body: RecoverPasswordIn, request: Request, db: Session = Depends(get_db)):
    ip = _client_ip(request)
    _check_rate_limit(ip, body.username)
    u = db.scalar(select(User).where(func.lower(User.username) == body.username.strip().lower()))
    norm = _normalize_recovery_code(body.recovery_code)
    if not u or not u.recovery_code_hash or not norm or not verify_password(norm, u.recovery_code_hash):
        _record_failure(ip, body.username)
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Invalid username or recovery code")
    _record_success(body.username)
    u.password_hash = hash_password(body.new_password)
    u.recovery_code_hash = None  # one-time use
    db.execute(delete(ApiToken).where(ApiToken.user_id == u.id))


@router.post("/auth/signup", response_model=UserOut, status_code=201,
             summary="Create an account (only if the admin enabled sign-up)")
def signup(body: SignupIn, db: Session = Depends(get_db)):
    if not runtime.get(db, "allow_signup"):
        raise HTTPException(403, "Sign-up is turned off on this server. Ask the admin for an account.")
    if db.scalar(select(User).where(func.lower(User.username) == body.username.lower())):
        raise HTTPException(409, "That username is taken")
    u = User(username=body.username, password_hash=hash_password(body.password))
    db.add(u)
    db.flush()
    return user_out(db, u)


@router.post("/auth/logout", status_code=204, summary="Revoke the token used for this request")
def logout(tok: ApiToken = Depends(current_token), db: Session = Depends(get_db)):
    db.delete(db.get(ApiToken, tok.id))


@router.get("/me", response_model=UserOut, summary="Who am I")
def me(user: User = Depends(current_user), db: Session = Depends(get_db)):
    return user_out(db, user)


@router.post("/me/password", status_code=204, summary="Change my password (logs out all other sessions and API tokens)")
def change_password(body: PasswordChange, tok: ApiToken = Depends(current_token), db: Session = Depends(get_db)):
    u = db.get(User, tok.user_id)
    if not verify_password(body.current_password, u.password_hash):
        raise HTTPException(400, "Current password is wrong")
    u.password_hash = hash_password(body.new_password)
    db.execute(delete(ApiToken).where(ApiToken.user_id == u.id, ApiToken.id != tok.id))


@router.post("/me/recovery-code", response_model=RecoveryCodeOut,
             summary="Generate a new one-time password recovery code (replaces any previous code)")
def generate_recovery_code(body: RecoveryCodeRequest, user: User = Depends(current_user), db: Session = Depends(get_db)):
    u = db.get(User, user.id)
    if not verify_password(body.current_password, u.password_hash):
        raise HTTPException(400, "Current password is wrong")
    code = _generate_recovery_code()
    u.recovery_code_hash = hash_password(_normalize_recovery_code(code))
    return RecoveryCodeOut(recovery_code=code)


@router.get("/tokens", response_model=list[TokenInfo], summary="List my sessions and API tokens")
def list_tokens(tok: ApiToken = Depends(current_token), db: Session = Depends(get_db)):
    rows = db.scalars(select(ApiToken).where(ApiToken.user_id == tok.user_id).order_by(ApiToken.id)).all()
    return [TokenInfo(id=r.id, kind=r.kind, name=r.name, prefix=r.prefix, created_at=r.created_at,
                      last_used_at=r.last_used_at, expires_at=r.expires_at, current=r.id == tok.id) for r in rows]


@router.post("/tokens", response_model=TokenOut, status_code=201,
             summary="Create a long-lived API token (for an app, a script, or Mira)")
def create_token(body: NewApiToken, user: User = Depends(current_user), db: Session = Depends(get_db)):
    raw, row = issue_token(db, user, "api", body.name, days=body.days)
    return TokenOut(token=raw, id=row.id, kind=row.kind, name=row.name, expires_at=row.expires_at)


@router.delete("/tokens/{token_id}", status_code=204, summary="Revoke one of my tokens")
def delete_token(token_id: int, user: User = Depends(current_user), db: Session = Depends(get_db)):
    row = db.get(ApiToken, token_id)
    if not row or row.user_id != user.id:
        raise HTTPException(404, "No such token")
    db.delete(row)
