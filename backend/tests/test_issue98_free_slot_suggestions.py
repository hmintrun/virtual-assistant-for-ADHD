"""Unit và integration tests cho API gợi ý khung giờ rảnh (non-binding) từ Google Calendar (Issue #98)."""

from __future__ import annotations

import zoneinfo
from datetime import UTC, datetime, timedelta
from unittest.mock import patch
from uuid import uuid4

import pytest
from httpx import ASGITransport, AsyncClient
from sqlalchemy import select

from app.api.deps import get_current_user, get_db
from app.api.v1 import calendar as calendar_router
from app.core.database import make_engine, session_factory
from app.core.security import resolve_dev_current_user
from app.main import app
from app.models.base import Base
from app.models.calendar import CalendarConnection
from app.models.planning import PlanningDraft
from app.models.session import Session as SessionModel
from app.models.step import Step as StepModel
from app.models.task import Task as TaskModel
from app.models.user import User, UserPreference
from app.schemas.calendar import CalendarEvent
from app.services.calendar_service import _resolve_uuid
from app.services.credential_crypto import encrypt_credentials
from app.services.google_calendar_client import (
    CalendarAuthError,
    CalendarClientError,
    FakeCalendarClient,
    get_calendar_client,
    reset_fake_calendar_client,
)
from app.services.planning.availability import compute_free_slot_suggestions

VN_TZ = zoneinfo.ZoneInfo("Asia/Ho_Chi_Minh")


@pytest.fixture
async def api_env():
    """Khởi tạo FastAPI AsyncClient + SQLite in-memory + FakeCalendarClient cô lập cho Issue #98."""
    reset_fake_calendar_client()
    engine = make_engine("sqlite+aiosqlite:///:memory:")
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    factory = session_factory(engine)

    async def override_db():
        async with factory() as db:
            yield db

    app.dependency_overrides[get_db] = override_db
    app.dependency_overrides[get_current_user] = resolve_dev_current_user
    try:
        async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
            yield client, factory
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


def test_compute_free_slot_suggestions_timezone_sleep_and_boundaries() -> None:
    """Kiểm tra thuần Python: múi giờ Asia/Ho_Chi_Minh vs UTC, lọc giờ ngủ, biên min_slot_minutes và now."""
    # Sự kiện 02:00-04:00 UTC == 09:00-11:00 +07:00
    ev = [
        CalendarEvent(
            connection_id="c1",
            google_calendar_id="primary",
            google_event_id="ev-1",
            start_at=datetime(2026, 12, 13, 2, 0, tzinfo=UTC),
            end_at=datetime(2026, 12, 13, 4, 0, tzinfo=UTC),
        )
    ]
    w_start = datetime(2026, 12, 13, 0, 0, tzinfo=UTC)
    w_end = datetime(2026, 12, 14, 0, 0, tzinfo=UTC)
    now = datetime(2026, 12, 12, 0, 0, tzinfo=UTC)

    vn_slots = compute_free_slot_suggestions(
        window_start=w_start,
        window_end=w_end,
        now=now,
        calendar_events=ev,
        proplan_busy_intervals=[],
        timezone_name="Asia/Ho_Chi_Minh",
    )
    utc_slots = compute_free_slot_suggestions(
        window_start=w_start,
        window_end=w_end,
        now=now,
        calendar_events=ev,
        proplan_busy_intervals=[],
        timezone_name="UTC",
    )
    assert vn_slots[0].start_at == datetime(2026, 12, 13, 0, 0, tzinfo=UTC)
    assert utc_slots[0].start_at == datetime(2026, 12, 13, 7, 0, tzinfo=UTC)

    # Biên min_slot_minutes=30: khe 29p bị loại, khe 30p được giữ
    day_start = datetime(2026, 12, 13, 7, 0, tzinfo=UTC)
    day_end = datetime(2026, 12, 13, 23, 0, tzinfo=UTC)
    proplan_busy = [
        (datetime(2026, 12, 13, 7, 29, tzinfo=UTC), datetime(2026, 12, 13, 10, 0, tzinfo=UTC)),
        (datetime(2026, 12, 13, 10, 30, tzinfo=UTC), datetime(2026, 12, 13, 23, 0, tzinfo=UTC)),
    ]
    edge_slots = compute_free_slot_suggestions(
        window_start=day_start,
        window_end=day_end,
        now=day_start,
        calendar_events=[],
        proplan_busy_intervals=proplan_busy,
        timezone_name="UTC",
        min_slot_minutes=30,
    )
    assert len(edge_slots) == 1
    assert edge_slots[0].start_at == datetime(2026, 12, 13, 10, 0, tzinfo=UTC)
    assert edge_slots[0].duration_minutes == 30
    assert edge_slots[0].binding is False

    # Cửa sổ quá khứ trả danh sách rỗng
    past_slots = compute_free_slot_suggestions(
        window_start=day_start - timedelta(days=2),
        window_end=day_start,
        now=day_start,
        calendar_events=[],
        proplan_busy_intervals=[],
        timezone_name="UTC",
    )
    assert past_slots == []


@pytest.mark.asyncio
async def test_free_slot_suggestions_endpoint_non_binding_and_subtracts_both_sources(api_env) -> None:
    """Endpoint trừ cả Google Calendar (kể cả all-day/overnight) + ProPlan, giữ nguyên Draft."""
    client, factory = api_env
    fake_cal = get_calendar_client()
    assert isinstance(fake_cal, FakeCalendarClient)

    uid = _resolve_uuid("user_a")
    conn_id = uuid4()
    draft_id = uuid4()
    task_id = uuid4()
    step_id = uuid4()

    fixed_now = datetime(2026, 12, 12, 3, 15, tzinfo=UTC)  # 10:15 +07:00
    day1_vn = datetime(2026, 12, 12, 0, 0, tzinfo=VN_TZ)
    initial_avail = {
        "timezone": "Asia/Ho_Chi_Minh",
        "weekly_rules": [{"weekday": 1, "start_local": "09:00", "end_local": "11:00"}],
        "date_overrides": [],
    }

    def _vn_iso(day_off: int, h: int, m: int) -> str:
        return (day1_vn + timedelta(days=day_off, hours=h, minutes=m)).isoformat()

    async with factory() as db:
        db.add(User(id=uid, email="user_a@gmail.com", hashed_password="pw", display_name="User A", is_active=True))
        await db.flush()
        db.add(UserPreference(user_id=uid, work_interval_seconds=1500, rest_interval_seconds=0, buffer_multiplier=1.0))
        db.add(
            CalendarConnection(
                id=conn_id,
                user_id=uid,
                provider="google",
                account_ref="user_a@gmail.com",
                read_calendar_ids=["user_a@gmail.com"],
                write_calendar_id="user_a@gmail.com",
                granted_scopes=["https://www.googleapis.com/auth/calendar"],
                connection_state="connected",
                credential_ref=encrypt_credentials(
                    {
                        "access_token": "tok_ok",
                        "stored_at": fixed_now.isoformat(),
                        "expires_in": 3600,
                        "user_id": str(uid),
                        "connection_id": str(conn_id),
                    }
                ),
            )
        )
        db.add(
            PlanningDraft(
                id=draft_id,
                user_id=uid,
                client_draft_id="draft-98-test",
                input_source="text",
                stage="collecting",
                summary_revision=1,
                summary_confirmed_revision=0,
                planning_input_revision=1,
                revision=1,
                summary={
                    "title": "Draft 98",
                    "description": "Test",
                    "scope": "Scope",
                    "can_plan": False,
                    "availability": initial_avail,
                    "clarification_issues": [],
                },
            )
        )
        db.add(TaskModel(id=task_id, user_id=uid, title="Confirmed", time_constraint={"kind": "window"}, status="pending", decomposition_state="complete"))
        await db.flush()
        db.add(StepModel(id=step_id, user_id=uid, task_id=task_id, order_index=0, title="Step 1", estimated_base_seconds=3600, remaining_base_seconds=3600, buffer_multiplier=1.0, estimate_source="user_confirmed", status="pending"))
        await db.flush()

        for h1, m1, h2, m2, st in [
            (13, 0, 14, 0, "scheduled"),
            (16, 0, 17, 0, "in_progress"),
            (18, 0, 19, 0, "cancelled"),
            (21, 0, 22, 0, "skipped"),
        ]:
            s = (day1_vn + timedelta(hours=h1, minutes=m1)).astimezone(UTC)
            e = (day1_vn + timedelta(hours=h2, minutes=m2)).astimezone(UTC)
            db.add(
                SessionModel(
                    user_id=uid,
                    step_id=step_id,
                    schedule_revision=1,
                    scheduled_start=s,
                    scheduled_end=e,
                    work_seconds=int((e - s).total_seconds()),
                    rest_seconds=0,
                    duration_seconds=int((e - s).total_seconds()),
                    segments=[{"order_index": 0, "kind": "work", "duration_seconds": int((e - s).total_seconds())}],
                    status=st,
                    start_state="waiting",
                )
            )
        await db.commit()

    fake_cal.mock_events["user_a@gmail.com"] = [
        {"id": "ev-1", "summary": "Họp", "status": "confirmed", "transparency": "opaque", "start": {"dateTime": _vn_iso(0, 11, 0)}, "end": {"dateTime": _vn_iso(0, 12, 0)}},
        {"id": "ev-trans", "summary": "Free", "status": "confirmed", "transparency": "transparent", "start": {"dateTime": _vn_iso(0, 14, 30)}, "end": {"dateTime": _vn_iso(0, 15, 30)}},
        {"id": "ev-cancel", "summary": "Cancel", "status": "cancelled", "transparency": "opaque", "start": {"dateTime": _vn_iso(0, 14, 0)}, "end": {"dateTime": _vn_iso(0, 16, 0)}},
        {"id": "ev-block", "summary": "Deep", "status": "confirmed", "transparency": "opaque", "start": {"dateTime": _vn_iso(0, 17, 0)}, "end": {"dateTime": _vn_iso(0, 19, 31)}},
        {"id": "ev-sync", "summary": "Sync", "status": "confirmed", "transparency": "opaque", "start": {"dateTime": _vn_iso(0, 20, 0)}, "end": {"dateTime": _vn_iso(0, 20, 30)}},
        {"id": "ev-night", "summary": "Night", "status": "confirmed", "transparency": "opaque", "start": {"dateTime": _vn_iso(0, 22, 0)}, "end": {"dateTime": _vn_iso(1, 8, 30)}},
        {"id": "ev-allday-d3", "summary": "Holiday", "status": "confirmed", "transparency": "opaque", "start": {"date": "2026-12-14"}, "end": {"date": "2026-12-15"}},
    ]

    with patch.object(calendar_router, "_current_utc_now", return_value=fixed_now):
        resp = await client.get(
            f"/api/v1/calendar/connections/{conn_id}/free-slot-suggestions",
            params={
                "window_start": day1_vn.astimezone(UTC).isoformat(),
                "window_end": (day1_vn + timedelta(days=3)).astimezone(UTC).isoformat(),
                "min_slot_minutes": 30,
                "timezone": "Asia/Ho_Chi_Minh",
            },
        )
    assert resp.status_code == 200, resp.text
    data = resp.json()["data"]
    assert data["binding"] is False
    assert data["source"] == "google_calendar_suggestion"
    got_pairs = [
        (
            datetime.fromisoformat(s["start_at"].replace("Z", "+00:00")).astimezone(VN_TZ).strftime("%m-%d %H:%M"),
            datetime.fromisoformat(s["end_at"].replace("Z", "+00:00")).astimezone(VN_TZ).strftime("%m-%d %H:%M"),
            s["duration_minutes"],
            s["binding"],
        )
        for s in data["slots"]
    ]
    assert got_pairs == [
        ("12-12 10:15", "12-12 11:00", 45, False),
        ("12-12 12:00", "12-12 13:00", 60, False),
        ("12-12 14:00", "12-12 16:00", 120, False),
        ("12-12 20:30", "12-12 22:00", 90, False),
        ("12-13 08:30", "12-13 23:00", 870, False),
    ]

    async with factory() as check_db:
        draft_after = await check_db.scalar(select(PlanningDraft).where(PlanningDraft.id == draft_id))
        assert draft_after is not None
        assert draft_after.revision == 1
        assert draft_after.summary["availability"] == initial_avail


@pytest.mark.asyncio
async def test_free_slot_suggestions_error_and_validation_guards(api_env) -> None:
    """Kiểm tra 404 connection lạ, 403 thiếu quyền, 422 tham số sai, 401 token hết hạn/needs_reconnect."""
    client, factory = api_env
    fake_cal = get_calendar_client()
    assert isinstance(fake_cal, FakeCalendarClient)

    uid = _resolve_uuid("user_a")
    other_uid = _resolve_uuid("user_b")
    conn_id = uuid4()
    other_conn_id = uuid4()
    reconn_id = uuid4()
    now_utc = datetime(2026, 12, 12, 3, 0, tzinfo=UTC)

    async with factory() as db:
        db.add(User(id=uid, email="user_a@gmail.com", hashed_password="pw", display_name="User A", is_active=True))
        db.add(User(id=other_uid, email="user_b@gmail.com", hashed_password="pw", display_name="User B", is_active=True))
        await db.flush()
        db.add(
            CalendarConnection(
                id=conn_id,
                user_id=uid,
                provider="google",
                account_ref="user_a@gmail.com",
                read_calendar_ids=["user_a@gmail.com"],
                write_calendar_id="user_a@gmail.com",
                granted_scopes=["https://www.googleapis.com/auth/calendar"],
                connection_state="connected",
                credential_ref=encrypt_credentials(
                    {
                        "access_token": "tok_a",
                        "stored_at": now_utc.isoformat(),
                        "expires_in": 3600,
                        "user_id": str(uid),
                        "connection_id": str(conn_id),
                    }
                ),
            )
        )
        db.add(
            CalendarConnection(
                id=reconn_id,
                user_id=uid,
                provider="google",
                account_ref="user_a_old@gmail.com",
                read_calendar_ids=["user_a_old@gmail.com"],
                write_calendar_id="user_a_old@gmail.com",
                granted_scopes=[],
                connection_state="needs_reconnect",
                credential_ref=encrypt_credentials({"access_token": "tok_old"}),
            )
        )
        db.add(
            CalendarConnection(
                id=other_conn_id,
                user_id=other_uid,
                provider="google",
                account_ref="user_b@gmail.com",
                read_calendar_ids=["user_b@gmail.com"],
                write_calendar_id="user_b@gmail.com",
                granted_scopes=[],
                connection_state="connected",
                credential_ref=encrypt_credentials({"access_token": "tok_b"}),
            )
        )
        await db.commit()

    w_s = now_utc.isoformat()
    w_e = (now_utc + timedelta(days=2)).isoformat()

    assert (await client.get(f"/api/v1/calendar/connections/{uuid4()}/free-slot-suggestions", params={"window_start": w_s, "window_end": w_e})).status_code == 404
    assert (await client.get(f"/api/v1/calendar/connections/{other_conn_id}/free-slot-suggestions", params={"window_start": w_s, "window_end": w_e})).status_code == 404

    r_reconn = await client.get(f"/api/v1/calendar/connections/{reconn_id}/free-slot-suggestions", params={"window_start": w_s, "window_end": w_e})
    assert r_reconn.status_code == 401 and r_reconn.json()["error"]["code"] == "CALENDAR_AUTH_REQUIRED"

    assert (await client.get(f"/api/v1/calendar/connections/{conn_id}/free-slot-suggestions", params={"window_start": w_s, "window_end": w_e, "timezone": "Mars/Phobos"})).status_code == 422
    assert (await client.get(f"/api/v1/calendar/connections/{conn_id}/free-slot-suggestions", params={"window_start": w_s, "window_end": (now_utc + timedelta(days=35)).isoformat()})).status_code == 422
    assert (await client.get(f"/api/v1/calendar/connections/{conn_id}/free-slot-suggestions", params={"window_start": w_s, "window_end": w_e, "active_start_local": "23:00", "active_end_local": "07:00"})).status_code == 422

    with (
        patch.object(calendar_router, "_current_utc_now", return_value=now_utc),
        patch.object(fake_cal, "list_events", side_effect=CalendarClientError("forbidden", status_code=403)),
    ):
        r_403 = await client.get(f"/api/v1/calendar/connections/{conn_id}/free-slot-suggestions", params={"window_start": w_s, "window_end": w_e})
    assert r_403.status_code == 403 and r_403.json()["error"]["code"] == "CALENDAR_PERMISSION_DENIED"

    with (
        patch.object(calendar_router, "_current_utc_now", return_value=now_utc),
        patch.object(fake_cal, "list_events", side_effect=CalendarAuthError("expired")),
    ):
        r_401 = await client.get(f"/api/v1/calendar/connections/{conn_id}/free-slot-suggestions", params={"window_start": w_s, "window_end": w_e})
    assert r_401.status_code == 401 and r_401.json()["error"]["code"] == "CALENDAR_AUTH_REQUIRED"
