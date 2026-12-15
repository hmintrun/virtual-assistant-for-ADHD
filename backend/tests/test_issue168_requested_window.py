"""UF6 #168 — cùng một lịch gốc cho từng yêu cầu, không gọi nhà cung cấp ngoài."""

from datetime import datetime, timedelta

import pytest
from httpx import ASGITransport, AsyncClient

from app.main import app
from app.models.session import Session as SessionRow
from app.models.task import Task as TaskRow
from app.services import reschedule_service
from tests.test_issue74_uf6_reschedule_edge_cases import TZ_VN
from tests.test_phase1_uf6_uf7_non_ai_fixes import _auth_headers, _make_mem_env, _seed_basic_task

NOW = datetime(2026, 12, 13, 0, 15, tzinfo=TZ_VN)
ORIGINAL = NOW.replace(day=15, hour=9, minute=0)
RULES = [
    {"weekday": 2, "start_local": "09:00", "end_local": "11:00"},
    *[
        {"weekday": 3, "start_local": f"{hour}:00", "end_local": f"{hour}:15"}
        for hour in (14, 15, 16)
    ],
]


async def create_and_read(monkeypatch, text, rules=None, *, original=ORIGINAL):
    engine, factory = await _make_mem_env()
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or NOW)
    try:
        async with factory() as db:
            ids = await _seed_basic_task(
                db,
                weekly_rules=rules if rules is not None else RULES,
                deadline_at=NOW.replace(day=16, hour=20, minute=0),
                sess_start=original,
                sess_duration_secs=2100,
                sess_work_secs=1800,
                sess_rest_secs=300,
                step_remaining_base_secs=1800,
            )
            task_row = await db.get(TaskRow, ids["task_id"])
            task_row.time_constraint = {**task_row.time_constraint, "start_at": NOW.isoformat()}
            await db.commit()
            await db.refresh(task_row)
            task_revision = task_row.revision
        user = ids["user_id"]
        task = str(ids["task_id"])
        async with AsyncClient(
            transport=ASGITransport(app=app), base_url="http://test/api/v1/"
        ) as client:
            response = await client.post(
                "proposals",
                headers=_auth_headers(user, "uf6-request-window"),
                json={
                    "trigger_reason": "user_reschedule",
                    "target_task_id": task,
                    "allowed_task_ids": [task],
                    "request_text": text,
                    "expected_base_schedule_revision": 1,
                    "expected_source_revisions": {
                        "task": task_revision,
                        "schedule": 1,
                        "availability": 1,
                        "settings": 1,
                        "calendar": 0,
                    },
                },
            )
            body = response.json()
            if response.status_code == 201:
                prop = body["data"]
                saved = await client.get(
                    "proposals/" + prop["proposal_id"], headers=_auth_headers(user)
                )
                assert saved.status_code == 200
                for key in ("feasibility", "proposed_changes"):
                    assert saved.json()["data"][key] == prop[key]
        async with factory() as db:
            session = await db.get(SessionRow, ids["sess_id"])
            assert session.schedule_revision == 1 and session.status == "scheduled"
            assert session.scheduled_start == original
            assert session.scheduled_end == original + timedelta(minutes=35)
        return response.status_code, body
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


@pytest.mark.parametrize(
    "text",
    [
        "giờ sang ngày 16 tháng 12 năm 2006",
        "Dời sang 16/12/2006",
        "Dời sang 31/02/2027",
        "Dời sang 10:00 ngày 31/02/2027",
        "Dời sang hôm qua",
        "Dời sang 2006-12-16",
    ],
)
async def test_invalid_target_never_falls_back_to_automatic_move(monkeypatch, text):
    status, body = await create_and_read(monkeypatch, text)
    assert status == 422, body
    assert body["error"]["code"] == "VALIDATION_ERROR"
    assert "ngày" in body["error"]["message"].lower()


@pytest.mark.parametrize(
    ("text", "code", "net", "longest", "missing"),
    [
        ("Dời sang ngày mai", "INSUFFICIENT_AVAILABILITY", 0, 0, 1800),
        ("Dời sang ngày 14 tháng 12 năm 2026", "INSUFFICIENT_AVAILABILITY", 0, 0, 1800),
        ("Dời sang 16/12/2026", "FRAGMENTED_FREE_SLOTS", 2700, 900, 0),
        ("Dời sang 19:55 ngày 16/12/2026", "DEADLINE_EXCEEDED", 0, 0, 1800),
    ],
)
async def test_requested_window(monkeypatch, text, code, net, longest, missing):
    status, body = await create_and_read(monkeypatch, text)
    assert status == 201, body
    prop = body["data"]
    assert not prop["proposed_changes"]["sessions_to_move"]
    f = prop["feasibility"]
    assert not f["confirmable"] and f["status"] == "infeasible"
    assert f["required_seconds"] == 1800 and f["deficit_seconds"] == missing
    detail = f["blocking_details"][0]
    assert detail["code"] == code and detail["longest_slot_seconds"] == longest
    assert detail["required_slot_seconds"] == 2100
    budget = f["breakdown"]
    assert budget["net_available_seconds"] == budget["raw_free_seconds"] == net
    summary = " ".join(budget["summary_lines"])
    assert "165 phút" not in summary and f"{net // 60} phút" in summary
    assert ("16/12" if "16/12" in text else "14/12") in summary
    assert f["earliest_feasible_end_at"] is None


async def test_exact_noop(monkeypatch):
    status, body = await create_and_read(monkeypatch, "Dời sang 09:00 ngày 15/12/2026")
    assert status == 409 and body["error"]["code"] == "INVALID_STATE_TRANSITION"


@pytest.mark.parametrize(
    ("text", "offset"),
    [
        ("Dời sang 10:00 ngày 15/12/2026", 60),
        ("Dời lịch giúp tôi", 35),  # Khe tiếp theo ngay sau phiên 09:00–09:35.
    ],
)
async def test_controls(monkeypatch, text, offset):
    status, body = await create_and_read(monkeypatch, text)
    assert status == 201, body
    prop = body["data"]
    assert prop["feasibility"]["confirmable"]
    (move,) = prop["proposed_changes"]["sessions_to_move"]
    assert datetime.fromisoformat(move["to_start"]) == ORIGINAL + timedelta(minutes=offset)


@pytest.mark.parametrize("text", ["Dời sang hôm nay", "Dời sang 13/12/2026", "Dời sang ngày mai"])
async def test_whole_local_day_includes_early_morning(monkeypatch, text):
    day = NOW + timedelta(days=int("mai" in text))
    rules = [*RULES, {"weekday": day.isoweekday(), "start_local": "07:00", "end_local": "08:00"}]
    status, body = await create_and_read(monkeypatch, text, rules)
    assert status == 201, body
    prop = body["data"]
    (move,) = prop["proposed_changes"]["sessions_to_move"]
    assert datetime.fromisoformat(move["to_start"]) == day.replace(hour=7, minute=0)
    assert prop["feasibility"]["breakdown"]["net_available_seconds"] == 3600


async def test_blocked_day_does_not_move_to_another_date(monkeypatch):
    rules = [{"weekday": 3, "start_local": "10:00", "end_local": "12:00"}]
    status, body = await create_and_read(monkeypatch, "Dời sang ngày mai", rules)
    assert status == 201, body
    prop = body["data"]
    assert not prop["feasibility"]["confirmable"]
    assert not prop["proposed_changes"]["sessions_to_move"]
    assert prop["feasibility"]["breakdown"]["net_available_seconds"] == 0


async def test_date_only_noop_before_nine(monkeypatch):
    original = NOW.replace(day=14, hour=8, minute=0)
    rules = [{"weekday": 1, "start_local": "08:00", "end_local": "08:40"}, *RULES]
    status, body = await create_and_read(monkeypatch, "Dời sang mai", rules, original=original)
    assert status == 409 and body["error"]["code"] == "INVALID_STATE_TRANSITION"
