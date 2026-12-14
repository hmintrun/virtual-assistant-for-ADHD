"""UF3: giờ người dùng chọn có ưu tiên hơn lời nhắc nghỉ hoặc thứ tự gợi ý."""

from datetime import timedelta

import pytest
from sqlalchemy import select

from app.models.session import Session
from app.models.step import Step
from app.models.user import UserPreference
from tests.test_uf6_schedule_recovery import _add_session, _proposal, _start
from tests.test_uf6_schedule_recovery import scenario as scenario


@pytest.mark.parametrize(
    "case,blocked",
    [
        ("early_16", False),
        ("early_60", False),
        ("completed", False),
        ("skipped", False),
        ("prior_step", False),
        ("gap_1", False),
        ("touching", False),
        ("overlap", True),
        ("deadline", True),
    ],
)
async def test_manual_start(scenario, case, blocked):
    clock, factory, seed, request = scenario
    now = clock[0]
    start = now + timedelta(minutes=int(case.split("_")[1]) if case.startswith("early") else 0)
    ids = await seed(start, now + timedelta(hours=4))
    async with factory() as db:
        if case == "deadline":
            clock[0] += timedelta(hours=4)
        elif case == "prior_step":
            step = await db.get(Step, ids["step_id"])
            step.order_index = 1
            await db.flush()
            db.add(
                Step(
                    user_id=ids["user_id"],
                    task_id=ids["task_id"],
                    order_index=0,
                    title="Bước chưa làm",
                    status="pending",
                    estimated_base_seconds=300,
                    remaining_base_seconds=300,
                    buffer_multiplier=1.2,
                    estimate_source="ai",
                )
            )
        elif not case.startswith("early"):
            delta = {"touching": 780, "overlap": 779, "gap_1": 840}.get(case, 60)
            other = await _add_session(db, ids, start + timedelta(seconds=delta))
            if case in ("completed", "skipped"):
                (await db.get(Session, other)).status = case
        await db.commit()
    data = await request(ids, *_start(ids, clock[0]), status=409 if blocked else 201)
    if blocked:
        assert data["code"] == "START_REQUIRES_REPLAN"
    else:
        assert data["total_planned_seconds"] == 780


@pytest.mark.parametrize("rest", [0, 420])
async def test_snapshot_exposes_advice(scenario, rest):
    clock, factory, seed, request = scenario
    ids = await seed(clock[0], clock[0] + timedelta(hours=4))
    async with factory() as db:
        pref = await db.scalar(
            select(UserPreference).where(UserPreference.user_id == ids["user_id"])
        )
        pref.rest_interval_seconds = rest
        await db.commit()
    data = await request(ids, *_start(ids, clock[0]), status=201)
    assert data["settings_snapshot"]["suggested_rest_seconds"] == rest


async def test_no_implicit_half_hour_shift(scenario):
    clock, factory, seed, request = scenario
    start = clock[0] + timedelta(hours=1)
    ids = await seed(start, start + timedelta(hours=5))
    async with factory() as db:
        await _add_session(db, ids, start + timedelta(hours=1))
    payload = _proposal(
        ids["task_id"],
        "user_reschedule",
        dict(task=1, schedule=1, availability=1, settings=1, calendar=0),
    )
    p = await request(ids, "proposals", payload)
    assert not p["proposed_changes"]["sessions_to_move"]
    assert not p["feasibility"]["confirmable"]
