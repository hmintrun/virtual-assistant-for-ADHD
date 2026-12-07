"""Tiện ích làm mới Google OAuth 2.0 Token hợp lệ cho CalendarConnection (read-only E2E-CAL-02).

Chỉ sử dụng luồng OAuth 2.0 chính thức (`access_type=offline&prompt=consent`) do người dùng
tương tác trên trình duyệt, mã hóa 8 trường credential chuẩn bằng Fernet (`credential_crypto`)
và KHÔNG bao giờ in secret (`access_token`, `refresh_token`, `client_secret`, `credential_ref`).
"""

from __future__ import annotations

import argparse
import asyncio
import json
import math
import os
import sys
from collections.abc import Mapping
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import TYPE_CHECKING, Any
from urllib.parse import parse_qs, urlsplit
from uuid import UUID

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

if TYPE_CHECKING:
    from app.services.google_calendar_client import CalendarClientInterface, GoogleCalendarClient


def load_env_file(env_path: Path, *, override: bool = False) -> list[str]:
    """Nạp biến môi trường từ file .env trước khi khởi tạo `app.core.config.settings`."""
    resolved = Path(env_path)
    if not resolved.is_file():
        raise FileNotFoundError(f"Environment file not found: {resolved}")

    loaded_keys: list[str] = []
    for raw_line in resolved.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export ") :].strip()
        if "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if not key:
            continue
        if len(val) >= 2 and val[0] == val[-1] and val[0] in {"'", '"'}:
            val = val[1:-1]
        if override or key not in os.environ:
            os.environ[key] = val
            loaded_keys.append(key)
    return loaded_keys


def extract_auth_code(*, code: str | None = None, callback_url: str | None = None) -> str:
    """Trích xuất OAuth authorization code từ `--code` hoặc URL callback `--callback-url`."""
    has_code = bool(code and code.strip())
    has_url = bool(callback_url and callback_url.strip())
    if has_code == has_url:
        raise ValueError("Provide exactly one of --code or --callback-url.")

    if has_code:
        assert code is not None
        cleaned = code.strip()
        if not cleaned:
            raise ValueError("Authorization code cannot be empty.")
        return cleaned

    assert callback_url is not None
    parsed = urlsplit(callback_url.strip())
    query = parse_qs(parsed.query)
    if "error" in query and query["error"]:
        raise ValueError(f"Google OAuth returned error: {query['error'][0]}")
    codes = query.get("code") or []
    extracted = str(codes[0]).strip() if codes else ""
    if not extracted:
        raise ValueError("Callback URL does not contain a non-empty 'code' query parameter.")
    return extracted


def build_consent_url(
    client: GoogleCalendarClient,
    *,
    state: str = "e2e_cal02_refresh",
    redirect_uri: str | None = None,
) -> str:
    """Tạo URL OAuth Consent Screen chính thức (bắt buộc `access_type=offline&prompt=consent`)."""
    return client.build_authorization_url(state=state, redirect_uri=redirect_uri)


_PLACEHOLDER_ACCOUNTS = frozenset({"", "unknown", "unknown@google.com", "unknown@gmail.com"})
_SENTINEL_CALENDAR_IDS = frozenset({"", "provision_new", "create_new"})


def _is_placeholder_account(value: str | None) -> bool:
    return (value or "").strip().lower() in _PLACEHOLDER_ACCOUNTS


def _ensure_utc_dt(dt: datetime | None) -> datetime:
    if dt is None:
        return datetime.now(UTC)
    return dt.replace(tzinfo=UTC) if dt.tzinfo is None else dt.astimezone(UTC)


def build_token_payload(
    *,
    token_data: Mapping[str, Any],
    user_id: UUID,
    connection_id: UUID,
    fallback_account_ref: str,
    stored_at: datetime | None = None,
) -> dict[str, Any]:
    """Chuẩn hóa đúng 8 khóa credential khớp `calendar_service.py`, chặn lưu nếu thiếu refresh_token."""
    access_token = str(token_data.get("access_token") or "").strip()
    if not access_token:
        raise ValueError("Google OAuth token payload is missing 'access_token'.")

    refresh_token = str(token_data.get("refresh_token") or "").strip()
    if not refresh_token:
        raise ValueError(
            "Google OAuth token payload is missing 'refresh_token'. "
            "Re-authorize using the consent URL with access_type=offline&prompt=consent."
        )

    raw_expires = token_data.get("expires_in", 3600)
    if isinstance(raw_expires, bool):
        expires_in = 3600
    elif isinstance(raw_expires, (int, float)) and math.isfinite(raw_expires) and int(raw_expires) > 0:
        expires_in = int(raw_expires)
    elif isinstance(raw_expires, str) and raw_expires.strip().isdigit() and int(raw_expires.strip()) > 0:
        expires_in = int(raw_expires.strip())
    else:
        expires_in = 3600

    token_type = str(token_data.get("token_type") or "Bearer").strip() or "Bearer"
    raw_account = str(token_data.get("account_ref") or "").strip()
    account_ref = (
        raw_account if not _is_placeholder_account(raw_account) else fallback_account_ref
    )
    ts = _ensure_utc_dt(stored_at)

    return {
        "access_token": access_token,
        "refresh_token": refresh_token,
        "expires_in": expires_in,
        "token_type": token_type,
        "account_ref": account_ref,
        "user_id": str(user_id),
        "connection_id": str(connection_id),
        "stored_at": ts.isoformat(),
    }


async def refresh_connection_tokens(
    session_maker: Any,
    *,
    client: CalendarClientInterface,
    code: str,
    redirect_uri: str | None = None,
    connection_id: UUID | None = None,
    verify_read_only: bool = True,
    now: datetime | None = None,
) -> dict[str, Any]:
    """Đổi auth code lấy token mới, mã hóa 8 khóa và kiểm tra đọc lịch [now-1d, now+10d]."""
    from sqlalchemy import select
    from sqlalchemy.orm.exc import StaleDataError

    from app.models.calendar import CalendarConnection
    from app.services.credential_crypto import encrypt_credentials

    ts = _ensure_utc_dt(now)

    async with session_maker() as db:
        stmt = select(CalendarConnection).where(CalendarConnection.provider == "google")
        if connection_id is not None:
            stmt = stmt.where(CalendarConnection.id == connection_id)
        else:
            stmt = (
                stmt.where(CalendarConnection.connection_state != "disconnected")
                .order_by(
                    CalendarConnection.updated_at.desc(),
                    CalendarConnection.created_at.desc(),
                )
                .limit(1)
            )
        conn = (await db.execute(stmt)).scalar_one_or_none()
        if conn is None:
            raise LookupError("No Google CalendarConnection record found in database.")

        target_id = conn.id
        target_user_id = conn.user_id
        stored_account_ref = str(conn.account_ref or "").strip()
        secondary_cal = str(conn.write_calendar_id or "").strip()
        expected_revision = int(conn.revision)

    token_data = await client.exchange_auth_code(code, redirect_uri=redirect_uri)
    raw_token_account = str(token_data.get("account_ref") or "").strip()
    if _is_placeholder_account(raw_token_account):
        raise ValueError(
            "Cannot confirm Google account identity: OAuth token response returned missing or unknown account_ref."
        )
    if (
        not _is_placeholder_account(stored_account_ref)
        and stored_account_ref.lower() != raw_token_account.lower()
    ):
        raise ValueError(
            "OAuth token account does not match stored CalendarConnection.account_ref."
        )
    effective_account_ref = raw_token_account
    payload = build_token_payload(
        token_data=token_data,
        user_id=target_user_id,
        connection_id=target_id,
        fallback_account_ref=effective_account_ref,
        stored_at=ts,
    )
    encrypted_ref = encrypt_credentials(payload)

    primary_count: int | None = None
    secondary_count: int | None = None
    window_from: datetime | None = None
    window_to: datetime | None = None
    verified_at: datetime | None = None
    if verify_read_only:
        window_from = ts - timedelta(days=1)
        window_to = ts + timedelta(days=10)
        access_tok = payload["access_token"]
        primary_events = await client.list_events(
            access_tok,
            effective_account_ref,
            time_min=window_from,
            time_max=window_to,
        )
        primary_count = len(primary_events)
        if (
            secondary_cal
            and secondary_cal.lower() not in _SENTINEL_CALENDAR_IDS
            and secondary_cal.lower() != effective_account_ref.lower()
        ):
            secondary_events = await client.list_events(
                access_tok,
                secondary_cal,
                time_min=window_from,
                time_max=window_to,
            )
            secondary_count = len(secondary_events)
        verified_at = ts

    raw_scope = token_data.get("scope")
    granted_scopes = (
        [s for s in str(raw_scope).split() if s]
        if isinstance(raw_scope, str) and raw_scope.strip()
        else None
    )

    async with session_maker() as db:
        conn = (
            await db.execute(
                select(CalendarConnection).where(CalendarConnection.id == target_id)
            )
        ).scalar_one_or_none()
        if conn is None:
            raise LookupError("Google CalendarConnection record disappeared before commit.")
        if int(conn.revision) != expected_revision:
            raise RuntimeError(
                "CalendarConnection revision changed concurrently during OAuth refresh."
            )

        conn.credential_ref = encrypted_ref
        conn.connection_state = "connected"
        if _is_placeholder_account(stored_account_ref):
            conn.account_ref = effective_account_ref
            existing_reads = list(conn.read_calendar_ids or [])
            updated_reads: list[str] = []
            seen_reads: set[str] = set()
            replaced_any = False
            for cal_id in existing_reads:
                candidate = (
                    effective_account_ref
                    if _is_placeholder_account(str(cal_id))
                    else str(cal_id).strip()
                )
                if _is_placeholder_account(str(cal_id)):
                    replaced_any = True
                if candidate and candidate.lower() not in seen_reads:
                    seen_reads.add(candidate.lower())
                    updated_reads.append(candidate)
            if not replaced_any and effective_account_ref.lower() not in seen_reads:
                updated_reads.insert(0, effective_account_ref)
            conn.read_calendar_ids = updated_reads
        if granted_scopes is not None:
            conn.granted_scopes = granted_scopes
        if verified_at is not None:
            conn.last_successful_sync_at = verified_at
        conn.updated_at = ts
        conn.revision = expected_revision + 1
        new_revision = int(conn.revision)
        final_sync_at = conn.last_successful_sync_at
        final_account_ref = conn.account_ref
        try:
            await db.commit()
        except StaleDataError as exc:
            await db.rollback()
            raise RuntimeError(
                "CalendarConnection revision changed concurrently during OAuth refresh commit."
            ) from exc

    return {
        "connection_id": str(target_id),
        "user_id": str(target_user_id),
        "account_ref": final_account_ref,
        "connection_state": "connected",
        "revision": new_revision,
        "last_successful_sync_at": (
            final_sync_at.isoformat() if final_sync_at is not None else None
        ),
        "verified_read_only": verify_read_only,
        "primary_events_count": primary_count,
        "secondary_events_count": secondary_count,
        "window_from": window_from.isoformat() if window_from is not None else None,
        "window_to": window_to.isoformat() if window_to is not None else None,
    }


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "Refresh stored Google Calendar OAuth tokens in PostgreSQL/SQLite using "
            "the official authorization code flow (never prints secret tokens)."
        )
    )
    parser.add_argument(
        "--env-file",
        type=Path,
        default=None,
        help="Optional path to .env file loaded before importing app settings.",
    )
    parser.add_argument(
        "--database-url",
        type=str,
        default=None,
        help="Optional async database URL overriding DATABASE_URL.",
    )
    parser.add_argument(
        "--connection-id",
        type=str,
        default=None,
        help="Optional UUID of CalendarConnection (defaults to latest google connection).",
    )
    parser.add_argument(
        "--redirect-uri",
        type=str,
        default=None,
        help="Optional OAuth redirect URI overriding GOOGLE_OAUTH_REDIRECT_URI.",
    )
    parser.add_argument(
        "--state",
        type=str,
        default="e2e_cal02_refresh",
        help="State string used when printing the consent URL.",
    )
    parser.add_argument(
        "--print-auth-url",
        action="store_true",
        help="Print the official Google OAuth consent URL (offline + consent) and exit.",
    )
    parser.add_argument(
        "--code",
        type=str,
        default=None,
        help="Authorization code returned by Google OAuth consent flow.",
    )
    parser.add_argument(
        "--callback-url",
        type=str,
        default=None,
        help="Full redirect callback URL containing ?code=... from Google OAuth.",
    )
    parser.add_argument(
        "--skip-verify",
        action="store_true",
        help="Skip post-refresh read-only Google Calendar list_events check.",
    )
    return parser


async def _run_cli(args: argparse.Namespace) -> int:
    from app.core.config import settings
    from app.core.database import make_engine, session_factory
    from app.services.google_calendar_client import GoogleCalendarClient

    client_id = settings.GOOGLE_OAUTH_CLIENT_ID.strip()
    client_secret = settings.GOOGLE_OAUTH_CLIENT_SECRET.strip()
    redirect_uri = (args.redirect_uri or settings.GOOGLE_OAUTH_REDIRECT_URI).strip()
    if not client_id or not client_secret:
        raise RuntimeError(
            "GOOGLE_OAUTH_CLIENT_ID and GOOGLE_OAUTH_CLIENT_SECRET must be configured."
        )

    client = GoogleCalendarClient(
        client_id=client_id,
        client_secret=client_secret,
        default_redirect_uri=redirect_uri,
    )

    if args.print_auth_url:
        url = build_consent_url(
            client,
            state=args.state,
            redirect_uri=args.redirect_uri,
        )
        print(url)
        return 0

    auth_code = extract_auth_code(code=args.code, callback_url=args.callback_url)
    db_url = (args.database_url or settings.DATABASE_URL).strip()
    conn_uuid = UUID(args.connection_id) if args.connection_id else None

    engine = make_engine(db_url)
    try:
        sm = session_factory(engine)
        summary = await refresh_connection_tokens(
            sm,
            client=client,
            code=auth_code,
            redirect_uri=args.redirect_uri,
            connection_id=conn_uuid,
            verify_read_only=not args.skip_verify,
        )
    finally:
        await engine.dispose()

    print(json.dumps(summary, indent=2, ensure_ascii=False))
    return 0


def main(argv: list[str] | None = None) -> int:
    """Entry point CLI: nạp `--env-file` trước rồi mới import `app.*` và thực thi."""
    parser = _build_parser()
    args = parser.parse_args(argv)
    if args.env_file is not None:
        load_env_file(args.env_file, override=True)
    return asyncio.run(_run_cli(args))


if __name__ == "__main__":
    raise SystemExit(main())
