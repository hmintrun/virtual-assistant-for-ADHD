"""Regression tests for WS4 OAuth refresh helper and dynamic-date E2E invariants."""

from __future__ import annotations

import json
from collections.abc import AsyncIterator
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any
from uuid import UUID, uuid4
from zoneinfo import ZoneInfo

import pytest
from httpx import ASGITransport, AsyncClient
from sqlalchemy import select

from app.api.deps import get_db
from app.core.config import settings
from app.core.database import make_engine, session_factory
from app.main import app
from app.models.base import Base
from app.models.calendar import CalendarConnection
from app.models.planning import ScheduleVersion
from app.models.schedule_proposal import RescheduleProposal
from app.models.session import Session
from app.models.settings import Availability
from app.models.step import Step
from app.models.task import Task
from app.models.user import User, UserPreference
from app.services import draft_service, plan_service, reschedule_service
from app.services.credential_crypto import decrypt_credentials, encrypt_credentials
from app.services.google_calendar_client import FakeCalendarClient, GoogleCalendarClient
from scripts.refresh_google_oauth_token import (
    build_consent_url,
    build_token_payload,
    extract_auth_code,
    load_env_file,
    refresh_connection_tokens,
)


@pytest.fixture
async def db_session_maker(tmp_path: Path) -> AsyncIterator[Any]:
    async_engine = make_engine(f"sqlite+aiosqlite:///{(tmp_path / 'ws4_e2e.sqlite3').as_posix()}")
    async with async_engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    try:
        yield session_factory(async_engine)
    finally:
        await async_engine.dispose()


@pytest.fixture
async def api_client(db_session_maker: Any) -> AsyncIterator[AsyncClient]:
    async def _override_get_db() -> AsyncIterator[Any]:
        async with db_session_maker() as db:
            yield db

    prev_override = app.dependency_overrides.get(get_db)
    app.dependency_overrides[get_db] = _override_get_db
    try:
        async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
            yield client
    finally:
        if prev_override is not None:
            app.dependency_overrides[get_db] = prev_override
        else:
            app.dependency_overrides.pop(get_db, None)


def test_oauth_refresh_helpers_env_preload_and_secret_guards(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    env_file = tmp_path / ".env.test"
    env_file.write_text(
        "# comment\n"
        "SAMPLE_REFRESH_KEY=\"secret_val_1\"\n"
        "export SAMPLE_OTHER='val_2'\n",
        encoding="utf-8",
    )
    monkeypatch.delenv("SAMPLE_REFRESH_KEY", raising=False)
    monkeypatch.delenv("SAMPLE_OTHER", raising=False)
    keys = load_env_file(env_file)
    assert keys == ["SAMPLE_REFRESH_KEY", "SAMPLE_OTHER"]

    assert extract_auth_code(code="  abc-code-123  ") == "abc-code-123"
    assert (
        extract_auth_code(
            callback_url="http://127.0.0.1:8000/api/v1/calendar/oauth/callback?state=s1&code=4%2F0AQ_test&scope=cal"
        )
        == "4/0AQ_test"
    )
    with pytest.raises(ValueError, match="exactly one"):
        extract_auth_code()
    with pytest.raises(ValueError, match="error"):
        extract_auth_code(callback_url="http://127.0.0.1:8000/cb?error=access_denied")

    client = GoogleCalendarClient(
        client_id="cid-123",
        client_secret="csec-456",
        default_redirect_uri="http://127.0.0.1:8000/cb",
    )
    consent_url = build_consent_url(client, state="st-xyz")
    assert "access_type=offline" in consent_url
    assert "prompt=consent" in consent_url
    assert "response_type=code" in consent_url
    assert "state=st-xyz" in consent_url

    uid = uuid4()
    cid = uuid4()
    with pytest.raises(ValueError, match="missing 'refresh_token'"):
        build_token_payload(
            token_data={"access_token": "ya29.only-access"},
            user_id=uid,
            connection_id=cid,
            fallback_account_ref="user@example.com",
        )

    payload = build_token_payload(
        token_data={
            "access_token": "ya29.access",
            "refresh_token": "1//0refresh",
            "expires_in": 3599,
            "token_type": "Bearer",
            "account_ref": "unknown@google.com",
        },
        user_id=uid,
        connection_id=cid,
        fallback_account_ref="real.user@gmail.com",
    )
    assert set(payload.keys()) == {
        "access_token",
        "refresh_token",
        "expires_in",
        "token_type",
        "account_ref",
        "user_id",
        "connection_id",
        "stored_at",
    }
    assert payload["account_ref"] == "real.user@gmail.com"
    assert payload["user_id"] == str(uid)
    assert payload["connection_id"] == str(cid)


@pytest.mark.asyncio
async def test_refresh_connection_tokens_encrypts_and_redacts_secrets(
    db_session_maker: Any,
) -> None:
    user_id = uuid4()
    conn_id = uuid4()
    async with db_session_maker() as db:
        db.add(User(id=user_id, email="oauth_refresh@test.local", display_name="OAuth", is_active=True))
        await db.flush()
        db.add(
            CalendarConnection(
                id=conn_id,
                user_id=user_id,
                provider="google",
                account_ref="oauth_refresh@gmail.com",
                read_calendar_ids=["oauth_refresh@gmail.com", "cal-sec-1"],
                write_calendar_id="cal-sec-1",
                granted_scopes=list(settings.GOOGLE_CALENDAR_DEFAULT_SCOPES),
                connection_state="needs_reauth",
                credential_ref="stale-encrypted-blob",
                revision=1,
            )
        )
        await db.commit()

    class _MockOAuthClient(FakeCalendarClient):
        async def exchange_auth_code(
            self, code: str, redirect_uri: str | None = None
        ) -> dict[str, Any]:
            assert code == "fresh-auth-code"
            _ = redirect_uri
            return {
                "access_token": "ya29.super_secret_access_tok",
                "refresh_token": "1//0super_secret_refresh_tok",
                "expires_in": 3600,
                "token_type": "Bearer",
                "account_ref": "oauth_refresh@gmail.com",
            }

        async def list_events(
            self,
            access_token: str,
            calendar_id: str,
            time_min: datetime,
            time_max: datetime,
        ) -> list[dict[str, Any]]:
            assert access_token == "ya29.super_secret_access_tok"
            _ = (time_min, time_max)
            return [{"id": f"ev-{calendar_id}-1"}]

    summary = await refresh_connection_tokens(
        db_session_maker,
        client=_MockOAuthClient(),
        code="fresh-auth-code",
        connection_id=conn_id,
        verify_read_only=True,
    )

    serialized = json.dumps(summary)
    assert "super_secret_access_tok" not in serialized
    assert "super_secret_refresh_tok" not in serialized
    assert "credential_ref" not in serialized
    assert summary["connection_state"] == "connected"
    assert summary["revision"] == 2
    assert summary["verified_read_only"] is True
    assert summary["primary_events_count"] == 1
    assert summary["secondary_events_count"] == 1

    async with db_session_maker() as db:
        row = (
            await db.execute(select(CalendarConnection).where(CalendarConnection.id == conn_id))
        ).scalar_one()
        assert row.connection_state == "connected"
        assert row.revision == 2
        assert row.last_successful_sync_at is not None
        assert summary["last_successful_sync_at"] is not None
        decrypted = decrypt_credentials(
            row.credential_ref,
            expected_user_id=str(user_id),
            expected_connection_id=str(conn_id),
        )
        assert decrypted["access_token"] == "ya29.super_secret_access_tok"
        assert decrypted["refresh_token"] == "1//0super_secret_refresh_tok"
        assert set(decrypted.keys()) == {
            "access_token",
            "refresh_token",
            "expires_in",
            "token_type",
            "account_ref",
            "user_id",
            "connection_id",
            "stored_at",
        }


@pytest.mark.asyncio
@pytest.mark.parametrize("fail_target", ["primary", "secondary"])
async def test_refresh_connection_tokens_keeps_old_state_when_verify_read_only_fails(
    db_session_maker: Any,
    fail_target: str,
) -> None:
    """PR #41 P2 (#4): list_events lỗi -> KHÔNG commit token mới, giữ nguyên revision/credential/trạng thái cũ."""
    user_id = uuid4()
    conn_id = uuid4()
    async with db_session_maker() as db:
        db.add(User(id=user_id, email=f"oauth_fail_{fail_target}@test.local", display_name="OAuth", is_active=True))
        await db.flush()
        db.add(
            CalendarConnection(
                id=conn_id,
                user_id=user_id,
                provider="google",
                account_ref="oauth_fail@gmail.com",
                read_calendar_ids=["oauth_fail@gmail.com", "cal-sec-fail"],
                write_calendar_id="cal-sec-fail",
                granted_scopes=list(settings.GOOGLE_CALENDAR_DEFAULT_SCOPES),
                connection_state="needs_reauth",
                credential_ref="stale-encrypted-blob",
                last_successful_sync_at=None,
                revision=1,
            )
        )
        await db.commit()

    class _FailingVerifyClient(FakeCalendarClient):
        async def exchange_auth_code(
            self, code: str, redirect_uri: str | None = None
        ) -> dict[str, Any]:
            _ = (code, redirect_uri)
            return {
                "access_token": "ya29.new_unverified_access",
                "refresh_token": "1//0new_unverified_refresh",
                "expires_in": 3600,
                "token_type": "Bearer",
                "account_ref": "oauth_fail@gmail.com",
            }

        async def list_events(
            self,
            access_token: str,
            calendar_id: str,
            time_min: datetime,
            time_max: datetime,
        ) -> list[dict[str, Any]]:
            _ = (access_token, time_min, time_max)
            if fail_target == "primary" and calendar_id == "oauth_fail@gmail.com":
                raise RuntimeError("403 insufficientPermissions on primary")
            if fail_target == "secondary" and calendar_id == "cal-sec-fail":
                raise RuntimeError("404 secondary write calendar missing")
            return []

    with pytest.raises(RuntimeError):
        await refresh_connection_tokens(
            db_session_maker,
            client=_FailingVerifyClient(),
            code="fresh-auth-code",
            connection_id=conn_id,
            verify_read_only=True,
        )

    async with db_session_maker() as db:
        row = (
            await db.execute(select(CalendarConnection).where(CalendarConnection.id == conn_id))
        ).scalar_one()
        assert row.credential_ref == "stale-encrypted-blob"
        assert row.connection_state == "needs_reauth"
        assert row.last_successful_sync_at is None
        assert row.revision == 1


@pytest.mark.asyncio
async def test_refresh_connection_tokens_handles_skip_verify_sentinel_mismatch_and_disconnected(
    db_session_maker: Any,
) -> None:
    user_id = uuid4()
    disc_id = uuid4()
    active_id = uuid4()
    async with db_session_maker() as db:
        db.add(User(id=user_id, email="oauth_adv@test.local", display_name="OAuthAdv", is_active=True))
        await db.flush()
        db.add_all(
            [
                CalendarConnection(
                    id=disc_id,
                    user_id=user_id,
                    provider="google",
                    account_ref="old_disc@gmail.com",
                    read_calendar_ids=["old_disc@gmail.com"],
                    write_calendar_id="provision_new",
                    granted_scopes=list(settings.GOOGLE_CALENDAR_DEFAULT_SCOPES),
                    connection_state="disconnected",
                    credential_ref="disc-blob",
                    revision=1,
                ),
                CalendarConnection(
                    id=active_id,
                    user_id=user_id,
                    provider="google",
                    account_ref="alice@gmail.com",
                    read_calendar_ids=["alice@gmail.com"],
                    write_calendar_id="provision_new",
                    granted_scopes=["scope-old"],
                    connection_state="needs_reauth",
                    credential_ref="old-active-blob",
                    last_successful_sync_at=None,
                    revision=1,
                ),
            ]
        )
        await db.commit()

    listed_calendars: list[str] = []

    class _VerifyClient(FakeCalendarClient):
        def __init__(self, *, returned_account: str = "alice@gmail.com") -> None:
            self._returned_account = returned_account

        async def exchange_auth_code(
            self, code: str, redirect_uri: str | None = None
        ) -> dict[str, Any]:
            _ = (code, redirect_uri)
            return {
                "access_token": "ya29.valid_tok",
                "refresh_token": "1//0valid_ref",
                "expires_in": 3600,
                "token_type": "Bearer",
                "account_ref": self._returned_account,
                "scope": "https://www.googleapis.com/auth/calendar.readonly",
            }

        async def list_events(
            self,
            access_token: str,
            calendar_id: str,
            time_min: datetime,
            time_max: datetime,
        ) -> list[dict[str, Any]]:
            _ = (access_token, time_min, time_max)
            listed_calendars.append(calendar_id)
            return []

    # 1. Account mismatch bị chặn trước khi ghi DB
    with pytest.raises(ValueError, match="account does not match"):
        await refresh_connection_tokens(
            db_session_maker,
            client=_VerifyClient(returned_account="bob@gmail.com"),
            code="code-bob",
            connection_id=active_id,
            verify_read_only=True,
        )

    # 2. verify_read_only=False giữ last_successful_sync_at = None và bỏ qua disconnected khi connection_id=None
    res_skip = await refresh_connection_tokens(
        db_session_maker,
        client=_VerifyClient(returned_account="alice@gmail.com"),
        code="code-skip",
        connection_id=None,
        verify_read_only=False,
    )
    assert res_skip["connection_id"] == str(active_id)
    assert res_skip["last_successful_sync_at"] is None
    assert listed_calendars == []

    # 3. verify_read_only=True bỏ qua sentinel write_calendar_id='provision_new' và cập nhật granted_scopes + last_successful_sync_at
    res_ok = await refresh_connection_tokens(
        db_session_maker,
        client=_VerifyClient(returned_account="alice@gmail.com"),
        code="code-ok",
        connection_id=active_id,
        verify_read_only=True,
    )
    assert listed_calendars == ["alice@gmail.com"]
    assert res_ok["secondary_events_count"] is None
    assert res_ok["last_successful_sync_at"] is not None
    async with db_session_maker() as db:
        row = (await db.execute(select(CalendarConnection).where(CalendarConnection.id == active_id))).scalar_one()
        assert row.revision == 3
        assert row.granted_scopes == ["https://www.googleapis.com/auth/calendar.readonly"]
        assert row.last_successful_sync_at is not None


@pytest.mark.asyncio
async def test_refresh_connection_tokens_with_expire_on_commit_true(tmp_path: Path) -> None:
    """Bảo đảm refresh_connection_tokens đọc thuộc tính trước commit nên không lỗi MissingGreenlet với expire_on_commit=True."""
    from sqlalchemy.ext.asyncio import async_sessionmaker

    eng = make_engine(f"sqlite+aiosqlite:///{(tmp_path / 'oauth_exp.sqlite3').as_posix()}")
    sf_exp = async_sessionmaker(eng, expire_on_commit=True)
    async with eng.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)

    uid = uuid4()
    cid = uuid4()
    try:
        async with sf_exp() as db:
            db.add(User(id=uid, email="exp@test.local", display_name="Exp", is_active=True))
            await db.flush()
            db.add(
                CalendarConnection(
                    id=cid,
                    user_id=uid,
                    provider="google",
                    account_ref="unknown@gmail.com",
                    read_calendar_ids=["unknown@google.com", "cal-extra"],
                    write_calendar_id="provision_new",
                    granted_scopes=list(settings.GOOGLE_CALENDAR_DEFAULT_SCOPES),
                    connection_state="needs_reauth",
                    credential_ref="old-blob",
                    revision=1,
                )
            )
            await db.commit()

        class _ExpClient(FakeCalendarClient):
            async def exchange_auth_code(
                self, code: str, redirect_uri: str | None = None
            ) -> dict[str, Any]:
                _ = (code, redirect_uri)
                return {
                    "access_token": "ya29.exp_tok",
                    "refresh_token": "1//0exp_ref",
                    "expires_in": 3600,
                    "token_type": "Bearer",
                    "account_ref": "real_user@gmail.com",
                }

            async def list_events(
                self,
                access_token: str,
                calendar_id: str,
                time_min: datetime,
                time_max: datetime,
            ) -> list[dict[str, Any]]:
                _ = (access_token, calendar_id, time_min, time_max)
                return []

        res = await refresh_connection_tokens(
            sf_exp,
            client=_ExpClient(),
            code="code-exp",
            connection_id=cid,
            verify_read_only=True,
            now=datetime(2026, 12, 7, 10, 0, 0),
        )
        assert res["revision"] == 2
        assert res["account_ref"] == "real_user@gmail.com"
        assert res["last_successful_sync_at"] == "2026-12-07T10:00:00+00:00"
        async with sf_exp() as check_db:
            upgraded = (
                await check_db.execute(select(CalendarConnection).where(CalendarConnection.id == cid))
            ).scalar_one()
            assert upgraded.read_calendar_ids == ["real_user@gmail.com", "cal-extra"]

        # Case-insensitive placeholder & secondary calendar + StaleDataError optimistic lock race
        pl_mixed = build_token_payload(
            token_data={
                "access_token": "tok2",
                "refresh_token": "ref2",
                "account_ref": "Unknown@Gmail.com",
            },
            user_id=uid,
            connection_id=cid,
            fallback_account_ref="real_user@gmail.com",
            stored_at=datetime(2026, 12, 7, 10, 0, 0),
        )
        assert pl_mixed["account_ref"] == "real_user@gmail.com"

        class _RacingClient(_ExpClient):
            async def list_events(
                self,
                access_token: str,
                calendar_id: str,
                time_min: datetime,
                time_max: datetime,
            ) -> list[dict[str, Any]]:
                async with sf_exp() as race_db:
                    c_row = (
                        await race_db.execute(
                            select(CalendarConnection).where(CalendarConnection.id == cid)
                        )
                    ).scalar_one()
                    c_row.revision = int(c_row.revision) + 1
                    await race_db.commit()
                return await super().list_events(access_token, calendar_id, time_min, time_max)

        with pytest.raises(RuntimeError, match="concurrently"):
            await refresh_connection_tokens(
                sf_exp,
                client=_RacingClient(),
                code="code-race",
                connection_id=cid,
                verify_read_only=True,
            )
    finally:
        await eng.dispose()


@pytest.mark.asyncio
@pytest.mark.parametrize("verify_read_only", [False, True])
@pytest.mark.parametrize(
    "unknown_ref",
    ["unknown", "unknown@google.com", "unknown@gmail.com", "Unknown@Gmail.com", "", None],
)
async def test_refresh_connection_tokens_rejects_unconfirmed_account_identity(
    db_session_maker: Any,
    verify_read_only: bool,
    unknown_ref: str | None,
) -> None:
    """PR #41 follow-up P2: Google trả account_ref unknown/rỗng -> từ chối ghi DB kể cả khi verify_read_only=False (--skip-verify)."""
    user_id = uuid4()
    conn_id = uuid4()
    async with db_session_maker() as db:
        db.add(User(id=user_id, email="oauth_unk@test.local", display_name="OAuthUnk", is_active=True))
        await db.flush()
        db.add(
            CalendarConnection(
                id=conn_id,
                user_id=user_id,
                provider="google",
                account_ref="real_owner@gmail.com",
                read_calendar_ids=["real_owner@gmail.com"],
                write_calendar_id="real_owner@gmail.com",
                granted_scopes=list(settings.GOOGLE_CALENDAR_DEFAULT_SCOPES),
                connection_state="needs_reauth",
                credential_ref="old-encrypted-blob",
                last_successful_sync_at=None,
                revision=1,
            )
        )
        await db.commit()

    list_calls = 0

    class _UnknownAccountClient(FakeCalendarClient):
        async def exchange_auth_code(
            self, code: str, redirect_uri: str | None = None
        ) -> dict[str, Any]:
            _ = (code, redirect_uri)
            out: dict[str, Any] = {
                "access_token": "ya29.unk_tok",
                "refresh_token": "1//0unk_ref",
                "expires_in": 3600,
                "token_type": "Bearer",
            }
            if unknown_ref is not None:
                out["account_ref"] = unknown_ref
            return out

        async def list_events(
            self,
            access_token: str,
            calendar_id: str,
            time_min: datetime,
            time_max: datetime,
        ) -> list[dict[str, Any]]:
            nonlocal list_calls
            _ = (access_token, calendar_id, time_min, time_max)
            list_calls += 1
            return []

    with pytest.raises(ValueError, match="Cannot confirm Google account identity"):
        await refresh_connection_tokens(
            db_session_maker,
            client=_UnknownAccountClient(),
            code="code-unk",
            connection_id=conn_id,
            verify_read_only=verify_read_only,
        )

    assert list_calls == 0
    async with db_session_maker() as db:
        row = (
            await db.execute(select(CalendarConnection).where(CalendarConnection.id == conn_id))
        ).scalar_one()
        assert row.credential_ref == "old-encrypted-blob"
        assert row.connection_state == "needs_reauth"
        assert row.account_ref == "real_owner@gmail.com"
        assert row.last_successful_sync_at is None
        assert row.revision == 1


def test_pinned_metaclass_clock_preserves_isinstance_and_zoneinfo(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    fixed = datetime(2028, 4, 15, 7, 30, 0, tzinfo=UTC)

    class _PinnedMeta(type):
        def __instancecheck__(cls, instance: Any) -> bool:
            return isinstance(instance, datetime)

    class _PinnedDatetime(datetime, metaclass=_PinnedMeta):
        @classmethod
        def now(cls, tz: Any = None) -> Any:  # type: ignore[override]
            return fixed.astimezone(tz) if tz is not None else fixed.replace(tzinfo=None)

    monkeypatch.setattr(draft_service, "datetime", _PinnedDatetime)
    monkeypatch.setattr(plan_service, "datetime", _PinnedDatetime)

    real_dt = datetime(2028, 4, 16, 12, 0, 0, tzinfo=UTC)
    assert isinstance(real_dt, draft_service.datetime)
    assert isinstance(real_dt, plan_service.datetime)

    vn_now = draft_service.datetime.now(ZoneInfo("Asia/Ho_Chi_Minh"))
    assert type(vn_now) is datetime
    assert vn_now.hour == 14
    assert vn_now.minute == 30


async def _seed_user_with_availability(
    db_session_maker: Any,
    email: str,
    monkeypatch: pytest.MonkeyPatch,
) -> tuple[UUID, UUID, str]:
    from app.core.security import issue_app_access_token

    monkeypatch.setattr(settings, "AUTH_MODE", "google")
    monkeypatch.setattr(
        settings,
        "JWT_SECRET_KEY",
        "dynamic-e2e-test-jwt-signing-key-at-least-32-bytes",
    )
    monkeypatch.setattr(
        settings,
        "GOOGLE_SIGN_IN_AUDIENCES",
        ["ws4-e2e-test.apps.googleusercontent.com"],
    )

    uid = uuid4()
    avail_id: UUID
    async with db_session_maker() as db:
        db.add(User(id=uid, email=email, display_name=email, is_active=True))
        await db.flush()
        db.add(
            UserPreference(
                user_id=uid,
                revision=1,
                effective_revision=1,
                work_interval_seconds=1500,
                rest_interval_seconds=300,
                micro_task_seconds=120,
                reminder_offsets=[900, 600, 300],
                buffer_multiplier=1.2,
                reminder_style="gentle",
            )
        )
        avail = Availability(
            user_id=uid,
            revision=1,
            timezone="UTC",
            weekly_rules=[
                {"weekday": d, "start_local": "00:00", "end_local": "23:59"}
                for d in range(1, 8)
            ],
            date_overrides=[],
            task_limits=[],
            source="manual",
            confirmed_at=datetime.now(UTC) - timedelta(days=2),
        )
        db.add(avail)
        db.add(
            ScheduleVersion(
                user_id=uid,
                revision=1,
                version_number=1,
                base_version=None,
                approved_at=datetime.now(UTC) - timedelta(days=2),
                affected_task_ids=[],
            )
        )
        await db.commit()
        avail_id = avail.id
    return uid, avail_id, issue_app_access_token(user_id=uid).access_token


@pytest.mark.asyncio
async def test_dynamic_future_dates_uf6_02_and_05_invariants(
    api_client: AsyncClient,
    db_session_maker: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    uid, avail_id, token = await _seed_user_with_availability(
        db_session_maker, "dynamic_uf6@test.local", monkeypatch
    )
    t0 = (datetime.now(UTC) + timedelta(days=2)).replace(hour=8, minute=0, second=0, microsecond=0)
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: t0)

    # Seed an Official Schedule session in relative future (no hardcoded 2026 dates).
    task_id = uuid4()
    step_id = uuid4()
    sess_id = uuid4()
    async with db_session_maker() as db:
        db.add(
            Task(
                id=task_id,
                user_id=uid,
                title="Dynamic Future UF6 Guard",
                scope="1 step",
                time_constraint={
                    "kind": "deadline",
                    "start_at": t0.isoformat(),
                    "deadline_at": (t0 + timedelta(days=3)).isoformat(),
                    "input_timezone": "UTC",
                },
                status="scheduled",
                revision=1,
            )
        )
        await db.flush()
        db.add(
            Step(
                id=step_id,
                user_id=uid,
                task_id=task_id,
                order_index=0,
                title="Bước 1",
                expected_output="Xong",
                estimated_base_seconds=1500,
                remaining_base_seconds=1500,
                buffer_multiplier=1.2,
                estimate_source="user",
                status="scheduled",
                revision=1,
            )
        )
        await db.flush()
        db.add(
            Session(
                id=sess_id,
                user_id=uid,
                step_id=step_id,
                scheduled_start=t0 + timedelta(minutes=30),
                scheduled_end=t0 + timedelta(minutes=60),
                title="Phiên tương lai",
                session_goal="Hoàn thành",
                expected_output="Done",
                micro_task_text="Mở file",
                micro_task_seconds=120,
                work_seconds=1500,
                rest_seconds=300,
                duration_seconds=1800,
                segments=[
                    {"order_index": 0, "kind": "work", "duration_seconds": 1500},
                    {"order_index": 1, "kind": "rest", "duration_seconds": 300},
                ],
                schedule_revision=1,
                status="scheduled",
                start_state="waiting",
                start_decision_due_at=t0 + timedelta(minutes=45),
            )
        )
        await db.commit()

    async with db_session_maker() as db:
        revs, _ = await reschedule_service._compute_db_source_revisions(db, uid)

    headers = {"Authorization": f"Bearer {token}", "Idempotency-Key": f"idem-{uuid4().hex}"}
    resp_prop = await api_client.post(
        "/api/v1/proposals",
        headers=headers,
        json={
            "trigger_reason": "user_reschedule",
            "target_task_id": str(task_id),
            "allowed_task_ids": [str(task_id)],
            "expected_base_schedule_revision": revs.schedule,
            "expected_source_revisions": {
                "task": revs.task,
                "schedule": revs.schedule,
                "availability": revs.availability,
                "settings": revs.settings,
                "calendar": revs.calendar,
            },
            "request_text": "Dời giúp tôi sang chiều hôm đó",
        },
    )
    assert resp_prop.status_code == 201, resp_prop.text
    prop_data = resp_prop.json()["data"]
    assert prop_data["status"] == "pending"

    # Closing app without approval preserves Official Schedule untouched.
    async with db_session_maker() as db:
        sess_row = (await db.execute(select(Session).where(Session.id == sess_id))).scalar_one()
        assert sess_row.scheduled_start == t0 + timedelta(minutes=30)

    # Advance live clock past proposed first slot -> approve returns 409 -> rebuild -> approve 200.
    moves = prop_data["proposed_changes"].get("sessions_to_move") or []
    first_proposed_start = t0 + timedelta(hours=18)
    if moves:
        raw_to = moves[0].get("to_start") or (moves[0].get("after") or {}).get("start")
        if isinstance(raw_to, str) and raw_to:
            first_proposed_start = datetime.fromisoformat(raw_to.replace("Z", "+00:00"))
    t_late = first_proposed_start + timedelta(hours=2)
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: t_late)
    resp_stale = await api_client.post(
        f"/api/v1/proposals/{prop_data['proposal_id']}/approve",
        headers={"Authorization": f"Bearer {token}", "Idempotency-Key": f"idem-{uuid4().hex}"},
        json={
            "expected_proposal_revision": prop_data["proposal_revision"],
            "expected_base_schedule_revision": prop_data["base_schedule_revision"],
            "expected_source_revisions": prop_data["source_revisions"],
        },
    )
    assert resp_stale.status_code == 409

    resp_rebuild = await api_client.post(
        f"/api/v1/proposals/{prop_data['proposal_id']}/rebuild",
        headers={"Authorization": f"Bearer {token}", "Idempotency-Key": f"idem-{uuid4().hex}"},
        json={"expected_proposal_revision": prop_data["proposal_revision"]},
    )
    assert resp_rebuild.status_code == 201, resp_rebuild.text
    rebuilt = resp_rebuild.json()["data"]

    resp_approve = await api_client.post(
        f"/api/v1/proposals/{rebuilt['proposal_id']}/approve",
        headers={"Authorization": f"Bearer {token}", "Idempotency-Key": f"idem-{uuid4().hex}"},
        json={
            "expected_proposal_revision": rebuilt["proposal_revision"],
            "expected_base_schedule_revision": rebuilt["base_schedule_revision"],
            "expected_source_revisions": rebuilt["source_revisions"],
        },
    )
    assert resp_approve.status_code == 200, resp_approve.text

    async with db_session_maker() as db:
        final_prop = (
            await db.execute(
                select(RescheduleProposal).where(
                    RescheduleProposal.id == UUID(rebuilt["proposal_id"])
                )
            )
        ).scalar_one()
        assert final_prop.status == "approved"


@pytest.mark.asyncio
async def test_cal02_planning_context_contract_fake_mode(
    api_client: AsyncClient,
    db_session_maker: Any,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(settings, "CALENDAR_PROVIDER_MODE", "fake")
    uid, avail_id, token = await _seed_user_with_availability(
        db_session_maker, "cal02_contract@test.local", monkeypatch
    )
    conn_id = uuid4()
    enc_ref = encrypt_credentials(
        {
            "access_token": "fake-access-token",
            "refresh_token": "fake-refresh-token",
            "expires_in": 3600,
            "token_type": "Bearer",
            "account_ref": "cal02_contract@gmail.com",
            "user_id": str(uid),
            "connection_id": str(conn_id),
            "stored_at": datetime.now(UTC).isoformat(),
        }
    )
    async with db_session_maker() as db:
        db.add(
            CalendarConnection(
                id=conn_id,
                user_id=uid,
                provider="google",
                account_ref="cal02_contract@gmail.com",
                read_calendar_ids=["cal02_contract@gmail.com"],
                write_calendar_id="cal-write",
                granted_scopes=list(settings.GOOGLE_CALENDAR_DEFAULT_SCOPES),
                connection_state="connected",
                credential_ref=enc_ref,
                revision=1,
            )
        )
        await db.commit()

    now_gc = datetime.now(UTC).replace(microsecond=0)
    resp = await api_client.post(
        "/api/v1/planning-contexts",
        headers={"Authorization": f"Bearer {token}", "Idempotency-Key": f"idem-{uuid4().hex}"},
        json={
            "availability_ref": {"availability_id": str(avail_id), "revision": 1},
            "from": (now_gc - timedelta(days=1)).isoformat(),
            "to": (now_gc + timedelta(days=10)).isoformat(),
            "selected_calendar_sources": [
                {"connection_id": str(conn_id), "google_calendar_id": "cal02_contract@gmail.com"}
            ],
            "manual_busy_intervals": [],
            "excluded_sources": [],
        },
    )
    assert resp.status_code == 201, resp.text
    data = resp.json()["data"]
    assert data["sync_state"] == "valid"
    assert isinstance(data["busy_intervals"], list)
