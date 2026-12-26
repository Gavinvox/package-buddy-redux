"""Interactive CLI helper to reset a user's password and revoke their sessions.

Usage inside Docker:
    docker exec -it packagebuddy python -m app.reset_password [username]
"""
from __future__ import annotations

import getpass
import sys

from sqlalchemy import delete, func, select

from . import config, db
from .models import ApiToken, User
from .security import hash_password


def reset_user_password(username: str, new_password: str) -> int:
    """Reset password for username and revoke all tokens. Returns revoked token count."""
    if len(new_password) < 8:
        raise ValueError("Password must be at least 8 characters.")
    with db.session_scope() as d:
        u = d.scalar(select(User).where(func.lower(User.username) == username.strip().lower()))
        if not u:
            raise LookupError(f"User '{username}' not found.")
        u.password_hash = hash_password(new_password)
        res = d.execute(delete(ApiToken).where(ApiToken.user_id == u.id))
        return res.rowcount or 0


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    db.init_engine(config.settings.db_path)

    with db.session_scope() as d:
        users = d.scalars(select(User).order_by(User.id)).all()
        if not users:
            print("No users exist in the database yet.", file=sys.stderr)
            return 1
        names = [u.username for u in users]

    if args:
        username = args[0].strip()
    elif len(names) == 1:
        username = names[0]
        print(f"Resetting password for user: {username}")
    else:
        print("Users:", ", ".join(names))
        username = input("Username to reset: ").strip()

    if not username:
        print("Aborted: no username given.", file=sys.stderr)
        return 1

    pw1 = getpass.getpass("New password (at least 8 characters): ")
    if len(pw1) < 8:
        print("Error: password must be at least 8 characters.", file=sys.stderr)
        return 1
    pw2 = getpass.getpass("Confirm new password: ")
    if pw1 != pw2:
        print("Error: passwords do not match.", file=sys.stderr)
        return 1

    try:
        revoked = reset_user_password(username, pw1)
    except (LookupError, ValueError) as e:
        print(f"Error: {e}", file=sys.stderr)
        return 1

    print(f"Password updated for '{username}'. Revoked {revoked} existing session/API token(s).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
