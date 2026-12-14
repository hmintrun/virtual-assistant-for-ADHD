"""Tái hiện các luồng UF3, UF5 và UF7 qua API thật trên SQLite cô lập."""

from datetime import UTC, datetime, timedelta
from uuid import UUID, uuid4

import pytest
from httpx import ASGITransport, AsyncClient
from sqlalchemy import select

from app.main import app
from app.models.execution import SessionRun
from app.models.session import Session
from app.models.step import Step
from app.models.task import Task
from app.models.user import UserPreference
from app.services import reschedule_service, run_service, settings_service
from tests.test_phase1_uf6_uf7_non_ai_fixes import (
    TZ_VN,
    _auth_headers,
    _make_mem_env,
    _seed_basic_task,
)


@pytest.fixture
async def scenario(monkeypatch):
    engine, factory = await _make_mem_env()
    clock = [datetime(2026, 12, 13, 10, tzinfo=TZ_VN)]

    def now(now=None):
        return (now or clock[0]).astimezone(UTC)

    monkeypatch.setattr(run_service, "_current_utc_now", now)
    monkeypatch.setattr(reschedule_service, "_current_utc_now", now)
    monkeypatch.setattr(settings_service, "_utc_now", now)

    async def seed(start, deadline, work=780):
        async with factory() as db:
            return await _seed_basic_task(
                db,
                weekly_rules=[
                    dict(weekday=i, start_local="08:00", end_local="23:59") for i in range(1, 8)
                ],
                deadline_at=deadline,
                sess_start=start,
                sess_duration_secs=work,
                sess_work_secs=work,
                step_remaining_base_secs=work * 5 // 6,
            )

    try:
        async with AsyncClient(
            transport=ASGITransport(app=app), base_url="http://test/api/v1/"
        ) as client:

            async def request(ids, path, data=None, method=None, status=None):
                resp = await client.request(
                    method or ("GET" if data is None else "POST"),
                    path,
                    headers=_auth_headers(ids["user_id"], str(uuid4())),
                    json=data,
                )
                if status is not None:
                    assert resp.status_code == status, resp.text
                else:
                    assert resp.is_success, resp.text
                return resp.json()["data" if resp.is_success else "error"]

            yield clock, factory, seed, request
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


def _start(ids, when):
    return f"sessions/{ids['sess_id']}/start", dict(
        device_id="test-phone", expected_schedule_revision=1, requested_start_at=when.isoformat()
    )


def _proposal(task, reason, revisions):
    return dict(
        trigger_reason=reason,
        target_task_id=str(task),
        allowed_task_ids=[str(task)],
        expected_base_schedule_revision=revisions["schedule"],
        expected_source_revisions=revisions,
    )


def _approve(proposal):
    return f"proposals/{proposal['proposal_id']}/approve", dict(
        expected_proposal_revision=proposal["proposal_revision"],
        expected_base_schedule_revision=proposal["base_schedule_revision"],
        expected_source_revisions=proposal["source_revisions"],
    )


@pytest.mark.parametrize("outcome", ["busy", "incomplete"])
@pytest.mark.parametrize("mode", ["free", "tight", "corrected"])
async def test_last_interrupted_session(scenario, outcome, mode):
    tight = mode == "tight"
    clock, factory, seed, request = scenario
    start = clock[0]
    deadline = start + timedelta(minutes=13 if tight else 120)
    ids = await seed(start, deadline)
    run = await request(ids, *_start(ids, start))
    clock[0] += timedelta(seconds=120)
    ended = await request(
        ids,
        f"runs/{run['run_id']}/end",
        dict(
            device_id="test-phone",
            expected_run_revision=run["run_revision"],
            event_id=str(uuid4()),
            ended_at=clock[0].isoformat(),
            end_reason="user_stopped",
            work_elapsed_seconds=120,
            rest_elapsed_seconds=0,
        ),
    )
    clock[0] += timedelta(seconds=1)
    ci = ended["check_in"]
    await request(
        ids,
        f"check-ins/{ci['checkin_id']}/response",
        dict(
            expected_response_revision=0,
            responded_at=clock[0].isoformat(),
            session_outcome=outcome,
            step_completed=False,
            task_completed=False,
        ),
        method="PUT",
    )

    async def propose():
        ctx = await request(ids, f"runs/{run['run_id']}/upcoming-schedule-context")
        return await request(
            ids,
            "proposals",
            _proposal(ctx["task_id"], f"checkin_{outcome}", ctx["source_revisions"]),
        )

    p = await propose()
    f = p["feasibility"]
    adds = p["proposed_changes"]["sessions_to_add"]
    assert f["required_seconds"] == 660
    if tight:
        assert not f["confirmable"] and f["blocking_reasons"] and f["blocking_details"]
        assert not adds
        assert (await request(ids, *_approve(p), status=409))["code"] == "PLAN_NOT_CONFIRMABLE"
        return
    assert f["confirmable"] and len(adds) == 1
    assert adds[0]["source_run_id"] == run["run_id"]
    after = adds[0]["after"]
    assert after["work_seconds"] == 660
    assert datetime.fromisoformat(after["start"]) >= start + timedelta(minutes=17)
    assert datetime.fromisoformat(after["end"]) <= deadline
    if mode == "corrected":
        async with factory() as db:
            saved = await db.get(SessionRun, UUID(run["run_id"]))
            saved.actual_work_seconds += 60
            await db.commit()
        assert (await request(ids, *_approve(p), status=409))["code"] == "SOURCE_CHANGED"
        return
    assert (await request(ids, *_approve(p)))["status"] == "approved"
    async with factory() as db:
        pending = (await db.scalars(select(Session).where(Session.status == "scheduled"))).all()
        assert len(pending) == 1 and pending[0].work_seconds == 660
    assert not (await propose())["proposed_changes"]["sessions_to_add"]


async def _add_session(db, ids, start, duration=780):
    row = Session(
        id=uuid4(),
        user_id=ids["user_id"],
        step_id=ids["step_id"],
        revision=1,
        scheduled_start=start,
        scheduled_end=start + timedelta(seconds=duration),
        micro_task_text="Mở tài liệu",
        micro_task_seconds=120,
        work_seconds=duration,
        rest_seconds=0,
        segments=[{"order_index": 0, "kind": "work", "duration_seconds": duration}],
        duration_seconds=duration,
        schedule_revision=1,
        status="scheduled",
        start_state="waiting",
        start_decision_due_at=start + timedelta(seconds=900),
    )
    db.add(row)
    await db.commit()
    return row.id


@pytest.mark.parametrize(
    "seconds,gap,trim",
    [
        (0, 900, 0),
        (1, 900, 1),
        (15, 900, 15),
        (30, 900, 30),
        (59, 900, 59),
        (59.5, 900, 60),
        (15, 914, 1),
        (59, 960, 0),
        (60, 900, None),
        (1, 899, None),
    ],
)
async def test_start_minute_preserves_gap(scenario, seconds, gap, trim):
    clock, factory, seed, request = scenario
    start = clock[0].replace(hour=23, minute=11)
    ids = await seed(start, start.replace(minute=59))
    other_start = start + timedelta(seconds=780 + gap)
    async with factory() as db:
        await _add_session(db, ids, other_start)
    clock[0] = start + timedelta(seconds=seconds)
    if trim is None:
        assert (await request(ids, *_start(ids, clock[0]), status=409))[
            "code"
        ] == "START_REQUIRES_REPLAN"
        return
    run = await request(ids, *_start(ids, clock[0]), status=201)
    assert datetime.fromisoformat(run["started_at"]) == clock[0]
    assert run["total_planned_seconds"] == 780 - trim
    assert sum(seg["duration_seconds"] for seg in run["segments"]) == 780 - trim
    assert datetime.fromisoformat(run["planned_ends_at"]) + timedelta(seconds=900) <= other_start
    async with factory() as db:
        original = await db.get(Session, ids["sess_id"])
        assert original.duration_seconds == 780


@pytest.mark.parametrize("seconds", [15, 75])
async def test_missed_start_nearest_slot(scenario, seconds):
    clock, factory, seed, request = scenario
    start = clock[0].replace(hour=23, minute=11)
    ids = await seed(start, start.replace(minute=59))
    async with factory() as db:
        await _add_session(db, ids, start + timedelta(minutes=28))
    clock[0] = start + timedelta(seconds=seconds)
    payload = _proposal(
        ids["task_id"],
        "missed_start",
        dict(task=1, schedule=1, availability=1, settings=1, calendar=0),
    )
    p = await request(ids, "proposals", payload)
    assert p["feasibility"]["confirmable"]
    a, b = p["proposed_changes"]["sessions_to_move"]
    assert (datetime.fromisoformat(a["to_start"]) - clock[0]).total_seconds() == 105
    assert (
        datetime.fromisoformat(b["to_start"]) - datetime.fromisoformat(a["to_end"])
    ).total_seconds() >= 900
    assert (await request(ids, *_approve(p)))["status"] == "approved"


@pytest.mark.parametrize("scope", ["expired", "mixed", "valid", "boundary", "tight"])
async def test_settings_excludes_expired_work_only(scenario, scope):
    clock, factory, seed, request = scenario
    now = clock[0]
    start = now + timedelta(hours=4)
    deadline = now.replace(hour=22)
    if scope in ("expired", "mixed", "boundary"):
        start -= timedelta(days=3)
        deadline = now if scope == "boundary" else deadline - timedelta(days=3)
    if scope == "tight":
        deadline = now + timedelta(minutes=20)
        start = now - timedelta(minutes=5)
    ids = await seed(start, deadline, work=1500)
    if scope == "mixed":
        async with factory() as db:
            task_id, step_id = uuid4(), uuid4()
            db.add(
                Task(
                    id=task_id,
                    user_id=ids["user_id"],
                    revision=1,
                    title="Đang còn hạn",
                    description="Việc còn hạn",
                    scope="1 phần",
                    importance=1,
                    status="in_progress",
                    decomposition_state="complete",
                    time_constraint=dict(
                        kind="deadline",
                        start_at=now.isoformat(),
                        deadline_at=now.replace(hour=22).isoformat(),
                        input_timezone="Asia/Ho_Chi_Minh",
                    ),
                )
            )
            await db.flush()
            db.add(
                Step(
                    id=step_id,
                    user_id=ids["user_id"],
                    task_id=task_id,
                    revision=1,
                    order_index=0,
                    title="Bước 1",
                    expected_output="Xong",
                    estimated_base_seconds=1250,
                    remaining_base_seconds=1250,
                    buffer_multiplier=1.2,
                    estimate_source="ai",
                    status="in_progress",
                )
            )
            await db.flush()
            await _add_session(
                db, dict(user_id=ids["user_id"], step_id=step_id), now + timedelta(hours=4), 1500
            )
    change = await request(
        ids,
        "settings/change-requests",
        dict(
            expected_preferences_revision=1,
            changes=dict(preferences=dict(work_interval_seconds=900)),
        ),
    )
    if scope in ("expired", "boundary"):
        assert change["application_state"] == "effective_from_next_session"
        assert change["pending_proposal_id"] is None
    else:
        assert change["application_state"] == "pending_review"
        p = await request(ids, "proposals/current")
        f = p["feasibility"]
        if scope == "tight":
            assert not f["confirmable"] and f["blocking_details"]
            return
        assert f["confirmable"] and not f["blocking_details"] and f["deficit_seconds"] == 0
        assert f["required_seconds"] == 1500
        if scope == "mixed":
            assert str(ids["task_id"]) not in p["affected_task_ids"]
        assert (await request(ids, *_approve(p)))["status"] == "approved"
    async with factory() as db:
        pref = await db.scalar(
            select(UserPreference).where(UserPreference.user_id == ids["user_id"])
        )
        assert pref.work_interval_seconds == 900
        if scope != "valid":
            old = await db.get(Session, ids["sess_id"])
            assert old.status == "scheduled" and old.scheduled_start == start
