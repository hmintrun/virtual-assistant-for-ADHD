"""Regression #139, #147. Dùng đúng đường xếp tự động khi không nhập giờ mong muốn."""

from datetime import UTC, datetime, timedelta
from zoneinfo import ZoneInfo

import pytest
from httpx import ASGITransport, AsyncClient

from app.core.database import make_engine, session_factory
from app.main import app
from app.models import Base
from app.models.session import Session as SessionRow
from app.schemas.reschedule import ProposalFeasibilityData
from app.services import reschedule_service
from app.services.reschedule.budget import count_suggestion_days
from app.services.reschedule.planner import _build_normal_proposal_plan
from tests.test_issue74_uf6_reschedule_edge_cases import TZ_VN, _seed_edge_case_env
from tests.test_phase1_uf6_uf7_non_ai_fixes import _auth_headers, _make_mem_env, _seed_basic_task

NOW = datetime(2026, 12, 12, 16, 48, tzinfo=TZ_VN)


async def plan(work, windows, *, copies=1, days=1, start_in=10, request_text=None):
    engine = make_engine("sqlite+aiosqlite:///:memory:")
    try:
        async with engine.begin() as conn:
            await conn.run_sync(Base.metadata.create_all)
        sessions = []
        for index in range(copies):
            start = NOW + timedelta(minutes=start_in, hours=index)
            sessions.append((index + 1, start, start + timedelta(seconds=work), "scheduled"))
        dates = {}
        for offset, start, end in windows:
            day = (NOW + timedelta(days=offset)).date().isoformat()
            dates.setdefault(day, []).append({"start_local": start, "end_local": end})
        deadline = NOW + timedelta(days=days)
        if days == 1:
            deadline = deadline.replace(hour=20, minute=56)
        async with session_factory(engine)() as db:
            env = await _seed_edge_case_env(
                db,
                now_ref=NOW,
                task1_deadline=deadline,
                task1_sessions=sessions,
                task2_sessions=[],
            )
            task_id = str(env["task1_id"])
            _, _, _, f, _ = await _build_normal_proposal_plan(
                db,
                env["user_id"],
                calc_now=NOW,
                trigger_reason="user_reschedule",
                target_task_id=task_id,
                allowed_task_ids=[task_id],
                request_text=request_text,
                allow_ai_rollback=False,
                override_availability={
                    "timezone": "Asia/Ho_Chi_Minh",
                    "weekly_rules": [],
                    "date_overrides": [
                        {"date": day, "intervals": ranges} for day, ranges in dates.items()
                    ],
                },
            )
            return ProposalFeasibilityData.model_validate_json(f.model_dump_json())
    finally:
        await engine.dispose()


@pytest.mark.parametrize("copies,missing", [(1, 0), (2, 1800)])
async def test_fragmented_shared_capacity(copies, missing):
    result = await plan(2100, [(0, "18:00", "18:20"), (0, "19:00", "19:20")], copies=copies)
    assert result.status == "infeasible" and not result.confirmable
    assert result.deficit_seconds == missing
    assert result.required_seconds == copies * 2100
    assert len(result.blocking_details) == copies
    assert len({item.session_id for item in result.blocking_details}) == copies
    first = result.blocking_details[0]
    assert first.longest_slot_seconds == 1200 and first.required_slot_seconds == 2100
    assert first.code == "FRAGMENTED_FREE_SLOTS"
    if missing == 0:
        assert result.suggested_extra_free_seconds_per_day is None
        assert result.earliest_feasible_end_at is None
        assert all("thiếu" not in line.lower() for line in result.breakdown.summary_lines)


@pytest.mark.parametrize("missing", [0, 1, 59, 60, 300])
async def test_actual_shortage_and_exact_fit(missing):
    result = await plan(2100 + missing, [(0, "18:00", "18:35")])
    assert result.deficit_seconds == missing
    assert result.confirmable == (missing == 0)
    assert result.required_seconds == 2100 + missing
    if missing:
        assert "INSUFFICIENT_AVAILABILITY" in {r.code for r in result.blocking_reasons}
    else:
        assert not result.blocking_details and result.suggestion_day_count is None


@pytest.mark.parametrize("days,offset", [(1, 1), (21, 1), (21, 7)])
async def test_only_available_dates_count(days, offset):
    result = await plan(441 * 60, [(0, "18:00", "20:20"), (offset, "18:00", "20:20")], days=days)
    assert result.deficit_seconds == 9660
    assert result.breakdown.net_available_seconds == 280 * 60
    assert result.suggested_extra_free_seconds_per_day == 5730
    assert result.required_seconds == 441 * 60
    assert result.suggestion_day_count == 2
    assert result.earliest_feasible_end_at is None
    assert not result.confirmable


def test_read_old_proposal_without_new_keys():
    old = ProposalFeasibilityData(status="infeasible", confirmable=False, deficit_seconds=60)
    assert old.required_seconds is None and old.suggestion_day_count is None
    assert not old.blocking_details


def test_unique_local_dates_and_exclusive_midnight():
    tz = ZoneInfo("Asia/Ho_Chi_Minh")
    start = datetime(2026, 12, 12, 15, 0, tzinfo=UTC)
    midnight = start + timedelta(hours=2)
    day = timedelta(days=1)
    assert count_suggestion_days([], start, tz) == 0
    assert count_suggestion_days([(start, midnight)], midnight, tz) == 0
    assert count_suggestion_days([(start, midnight), (start, midnight)], start, tz) == 1
    assert count_suggestion_days([(start, midnight + day)], start, tz) == 2


async def test_current_session_fits_until_explicit_shift():
    # #199 Giữ nguyên 18:00–18:35 nếu người dùng chưa yêu cầu giờ khác.
    windows = [(0, "18:00", "18:40")]
    unchanged = await plan(2100, windows, start_in=72)
    assert unchanged.status == "feasible" and unchanged.deficit_seconds == 0
    assert not unchanged.confirmable
    result = await plan(2100, windows, start_in=72, request_text="từ 18:30 hôm nay")
    # Người dùng chỉ định giờ cụ thể có thể chọn ngoài khung thường lệ (#168).
    assert result.confirmable and result.deficit_seconds == 0
    assert result.suggested_extra_free_seconds_per_day is None
    assert any("18:30" in line for line in result.breakdown.summary_lines)


async def test_gap_between_sessions_is_not_missing_work():
    result = await plan(1500, [(0, "18:00", "18:50")], copies=2)
    assert result.breakdown.net_available_seconds == result.required_seconds == 3000
    assert not result.confirmable
    assert result.deficit_seconds == 0
    assert result.suggested_extra_free_seconds_per_day is None
    assert result.blocking_details[0].code == "INTER_SESSION_GAP"


async def test_empty_window_does_not_suggest_dividing_by_the_horizon():
    result = await plan(2100, [], days=21)
    assert not result.confirmable
    assert result.deficit_seconds == 2100
    assert result.suggestion_day_count is None
    assert result.suggested_extra_free_seconds_per_day is None


@pytest.mark.parametrize("fragmented", [True, False])
async def test_uf6_http_budget_and_blocked_approval(monkeypatch, fragmented):
    engine, factory = await _make_mem_env()
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or NOW)
    windows = [("18:00", "18:20"), ("19:00", "19:20")] if fragmented else [("18:00", "18:30")]
    work = 2100 if fragmented else 1801
    try:
        async with factory() as db:
            ids = await _seed_basic_task(
                db,
                weekly_rules=[
                    {"weekday": NOW.isoweekday(), "start_local": s, "end_local": e}
                    for s, e in windows
                ],
                deadline_at=NOW.replace(hour=21, minute=0),
                sess_start=NOW + timedelta(minutes=10),
                sess_duration_secs=work,
                sess_work_secs=work,
            )
        user_id = ids["user_id"]
        async with AsyncClient(
            transport=ASGITransport(app=app), base_url="http://test/api/v1/"
        ) as client:
            response = await client.post(
                "proposals",
                headers=_auth_headers(user_id, "budget-create"),
                json={
                    "trigger_reason": "user_reschedule",
                    "target_task_id": str(ids["task_id"]),
                    "allowed_task_ids": [str(ids["task_id"])],
                    "expected_base_schedule_revision": 1,
                    "expected_source_revisions": {
                        "task": 1,
                        "schedule": 1,
                        "availability": 1,
                        "settings": 1,
                        "calendar": 0,
                    },
                },
            )
            assert response.status_code == 201, response.text
            prop = response.json()["data"]
            path = "proposals/" + prop["proposal_id"]
            f = prop["feasibility"]
            assert f["status"] == "infeasible" and not f["confirmable"]
            assert f["required_seconds"] == work
            assert f["deficit_seconds"] == (0 if fragmented else 1)
            assert f["blocking_details"][0]["session_id"] == str(ids["sess_id"])
            if fragmented:
                assert f["suggested_extra_free_seconds_per_day"] is None
                assert f["blocking_details"][0]["code"] == "FRAGMENTED_FREE_SLOTS"
            saved = await client.get(path, headers=_auth_headers(user_id))
            assert saved.json()["data"]["feasibility"] == f
            response = await client.post(
                path + "/approve",
                headers=_auth_headers(user_id, "budget-approve"),
                json={
                    "expected_proposal_revision": prop["proposal_revision"],
                    "expected_base_schedule_revision": 1,
                    "expected_source_revisions": prop["source_revisions"],
                },
            )
            assert response.status_code == 409
            assert response.json()["error"]["code"] == "PLAN_NOT_CONFIRMABLE"
        async with factory() as db:
            original = await db.get(SessionRow, ids["sess_id"])
            assert original.schedule_revision == 1
            assert original.scheduled_start == NOW + timedelta(minutes=10)
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()
