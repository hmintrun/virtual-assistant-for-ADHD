"""API and planner regressions for the backend parts of #82, #89 and #74."""

from datetime import UTC, datetime, timedelta
from statistics import median
from time import perf_counter
from typing import cast

import pytest

from app.core.database import make_engine, session_factory
from app.core.errors import AppError
from app.models import Base, Session, Step, Task
from app.repositories import run_repository
from app.services import reschedule_service, run_service
from app.services.reschedule.planner import (
    _build_normal_proposal_plan,
    _extract_request_cursor_from_text,
)
from tests.test_issue74_uf6_reschedule_edge_cases import TZ_VN, _seed_edge_case_env
from tests.test_issue96_uf2_decomposition_reuse import patch_summary
from tests.test_local_planning_regressions import env as env
from tests.test_local_planning_regressions import headers, ready
from tests.test_local_planning_regressions import payload as payload
from tests.test_w05_execution_checkin import _start_run
from tests.test_w05_execution_checkin import w05_client as w05_client
from tests.test_w05_execution_checkin import w05_env as w05_env


def _availability(day, end):
    return {
        "timezone": "UTC",
        "weekly_rules": [],
        "date_overrides": [
            {"date": day, "intervals": [{"start_local": "09:00", "end_local": end}]}
        ],
    }


async def _candidate(client, draft, *, manual=False):
    data = {
        "source_summary_revision": draft["summary_revision"],
        "source_planning_input_revision": draft["planning_input_revision"],
    }
    if manual:
        data["manual_steps"] = [
            {
                "title": "Viết báo cáo",
                "expected_output": "Hai trang báo cáo",
                "estimated_base_seconds": 1800,
                "order_index": 0,
            }
        ]
    reply = await client.post(
        f"/api/v1/drafts/{draft['draft_id']}/candidates", headers=headers(), json=data
    )
    assert reply.status_code == 201, reply.text
    return reply.json()["data"]


async def test_issue82_reads_only_feasibility_from_current_revision(env, payload):
    client = env["client"]
    day = payload["summary"]["time_constraint"]["start_at"][:10]
    payload["summary"]["availability"] = _availability(day, "09:10")
    draft = await ready(env, payload)
    initial = await _candidate(client, draft, manual=True)
    short_draft = await patch_summary(env, draft, {"availability": _availability(day, "09:20")})
    partial = await _candidate(client, short_draft)
    long_draft = await patch_summary(
        env, short_draft, {"availability": _availability(day, "10:30")}
    )
    feasible = await _candidate(client, long_draft)

    expired_write = await client.patch(
        f"/api/v1/drafts/{draft['draft_id']}",
        headers=headers(),
        json={
            "expected_summary_revision": draft["summary_revision"],
            "expected_planning_input_revision": draft["planning_input_revision"],
            "changes": {"summary": {"availability": _availability(day, "11:00")}},
        },
    )
    assert expired_write.status_code == 409, expired_write.text
    url = f"/api/v1/candidates/{feasible['candidate_id']}"
    after_failed_update = (await client.get(url)).json()["data"]
    assert after_failed_update["stale"] is False

    beyond = _availability(day, "09:20")
    beyond["date_overrides"][0]["intervals"].append({"start_local": "18:15", "end_local": "19:00"})
    late_slots = await patch_summary(env, long_draft, {"availability": beyond})
    late_candidate = await _candidate(client, late_slots)
    assert late_candidate["feasibility"]["deficit_seconds"] == 960
    print("82 beyond deadline", late_candidate["feasibility"]["deficit_seconds"])
    fresh_read = await client.get(url)
    assert fresh_read.status_code == 200, fresh_read.text
    stale = fresh_read.json()["data"]
    reported = stale["feasibility"]
    print(
        "82",
        [
            {
                "rev": (
                    candidate["source_summary_revision"],
                    candidate["source_planning_input_revision"],
                ),
                "status": candidate["feasibility"]["status"],
                "deficit": candidate["feasibility"]["deficit_seconds"],
            }
            for candidate in (initial, partial, feasible)
        ],
        "failed_update",
        expired_write.status_code,
        "stale",
        reported,
    )
    assert [c["feasibility"]["deficit_seconds"] for c in (initial, partial, feasible)] == [
        1560,
        960,
        0,
    ]
    assert all(
        c["steps"][0]["estimated_base_seconds"] == 1800 for c in (initial, partial, feasible)
    )
    assert stale["stale"] is True
    assert stale["review_revision"] == feasible["review_revision"]
    assert stale["steps"] == feasible["steps"]
    assert reported["status"] == "not_checked"
    assert reported["fully_scheduled"] is False
    assert reported["deficit_seconds"] is None
    assert reported["earliest_feasible_end_at"] is None
    assert reported["blocking_reasons"][0]["code"] == "SOURCE_CHANGED"


async def test_issue89_run_detail_is_consistent_during_submit(w05_client, w05_env, monkeypatch):
    start = cast(datetime, w05_env["scheduled_start"])
    monkeypatch.setattr(
        run_service, "_current_utc_now", lambda now=None: (now or start).astimezone(UTC)
    )
    run = await _start_run(w05_client, w05_env)
    run_id = run["run_id"]
    end = start + timedelta(minutes=30)
    clock = [end]
    monkeypatch.setattr(
        run_service, "_current_utc_now", lambda now=None: (now or clock[0]).astimezone(UTC)
    )
    ended = await w05_client.post(
        f"/api/v1/runs/{run_id}/end",
        headers=headers(),
        json={
            "device_id": "android_pixel_8",
            "expected_run_revision": 1,
            "event_id": "ev-issue89",
            "ended_at": end.isoformat(),
            "end_reason": "timer_elapsed",
            "work_elapsed_seconds": 1500,
            "rest_elapsed_seconds": 300,
        },
    )
    assert ended.status_code == 200, ended.text
    info = ended.json()["data"]
    checkin = info["check_in"]
    answer_url = f"/api/v1/check-ins/{checkin['checkin_id']}/response"
    run_url = f"/api/v1/runs/{run_id}"
    idem = headers()
    body = {
        "expected_response_revision": 0,
        "responded_at": end.isoformat(),
        "session_outcome": "completed",
        "step_completed": False,
        "task_completed": False,
    }
    submitted = []

    async def submit():
        started = perf_counter()
        reply = await w05_client.put(answer_url, headers=idem, json=body)
        submitted.append((reply, (perf_counter() - started) * 1000))
        assert reply.status_code == 200, reply.text

    original = run_repository.get_final_checkin

    async def submit_between_reads(db, owner, target):
        if not submitted:
            await submit()
        return await original(db, owner, target)

    joined_read = getattr(run_repository, "get_run_with_final_checkin", None)

    async def submit_after_snapshot(db, owner, *, run_id=None):
        snapshot = await joined_read(db, owner, run_id=run_id)
        if not submitted:
            await submit()
        return snapshot

    with monkeypatch.context() as hooks:
        # Ghi từ một request riêng ngay sau khi phần Run đã được đọc.
        hooks.setattr(run_repository, "get_final_checkin", submit_between_reads)
        if joined_read is not None:
            hooks.setattr(run_repository, "get_run_with_final_checkin", submit_after_snapshot)
        during = await w05_client.get(run_url)
    assert submitted
    assert during.status_code == 200, during.text
    during_data = during.json()["data"]
    reloaded = []
    reload_times = []
    for _ in range(10):
        started = perf_counter()
        reply = await w05_client.get(run_url)
        reload_times.append((perf_counter() - started) * 1000)
        assert reply.status_code == 200, reply.text
        reloaded.append(reply.json()["data"])
    replay = await w05_client.put(answer_url, headers=idem, json=body)
    assert replay.status_code == 200, replay.text
    assert replay.json()["data"]["response_revision"] == checkin["response_revision"] + 1
    active = await w05_client.get("/api/v1/runs/active")
    assert active.json()["data"] is None
    other_start = cast(datetime, w05_env["session1b_start"])
    clock[0] = other_start
    other = await _start_run(
        w05_client,
        {**w05_env, "session_id": w05_env["session1b_id"], "scheduled_start": other_start},
    )
    other_id = other["run_id"]
    clock[0] = other_start + timedelta(seconds=1800)
    second_end = await w05_client.post(
        f"/api/v1/runs/{other_id}/end",
        headers=headers(),
        json={
            "device_id": "android_pixel_8",
            "expected_run_revision": 1,
            "event_id": "ev-issue89-other",
            "ended_at": clock[0].isoformat(),
            "end_reason": "timer_elapsed",
            "work_elapsed_seconds": 1500,
            "rest_elapsed_seconds": 300,
        },
    )
    assert second_end.status_code == 200, second_end.text
    other_after = (await w05_client.get(f"/api/v1/runs/{other_id}")).json()["data"]
    assert other_after["check_in"]["response_state"] == "open"
    assert other_after["check_in"]["checkin_id"] != checkin["checkin_id"]
    assert (await w05_client.get(run_url)).json()["data"]["check_in"][
        "response_state"
    ] == "answered"
    print("89 other run", other_after["run_state"], other_after["check_in"]["response_state"])
    pair = (during_data["run_state"], during_data["check_in"]["response_state"])
    print(
        "89",
        {
            "before": (info["run_state"], checkin["response_state"]),
            "interleaved": pair,
            "reload": [(r["run_state"], r["check_in"]["response_state"]) for r in reloaded[:1]],
            "put_ms": round(submitted[0][1], 2),
            "median_get_ms": round(median(reload_times), 2),
            "max_get_ms": round(max(reload_times), 2),
        },
    )
    assert pair in {("awaiting_checkin", "open"), ("closed", "answered")}
    assert all(
        r["run_state"] == "closed" and r["check_in"]["response_state"] == "answered"
        for r in reloaded
    )
    async with w05_env["sessions"]() as db:
        step = await db.get(Step, w05_env["step_id"])
        task = await db.get(Task, w05_env["task_id"])
        assert step.status != "completed" and task.status != "completed"


@pytest.mark.parametrize(
    ("clock", "expected_code"),
    [
        ("07:30", "VALIDATION_ERROR"),
        ("08:15", "INVALID_STATE_TRANSITION"),
        ("08:20", None),
        ("09:30", None),
    ],
)
async def test_issue74_explicit_clock_validates_past_and_distinguishes_noop(
    tmp_path, clock, expected_code
):
    engine = make_engine(f"sqlite+aiosqlite:///{(tmp_path / 'clock.db').as_posix()}")
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    sf = session_factory(engine)
    now = datetime(2026, 12, 10, 8, 0, tzinfo=TZ_VN)

    def at(hh, mm=0):
        return now.replace(hour=hh, minute=mm)

    request = f"Đổi sang {clock} ngày 10/12/2026"
    hours, minutes = map(int, clock.split(":"))
    parsed, is_explicit = _extract_request_cursor_from_text(request, now, TZ_VN)
    assert is_explicit and parsed == at(hours, minutes), (request, parsed)
    try:
        async with sf() as db:
            seeded = await _seed_edge_case_env(
                db,
                now_ref=now,
                task1_deadline=at(10),
                task1_sessions=[(1, at(8, 15), at(8, 45), "scheduled")],
                task2_sessions=[(1, at(11), at(11, 30), "scheduled")],
            )
            runs = []
            for _ in range(10):
                started = perf_counter()
                try:
                    _, _, changes, feasibility, _ = await _build_normal_proposal_plan(
                        db,
                        seeded["user_id"],
                        calc_now=now,
                        trigger_reason="user_reschedule",
                        target_task_id=str(seeded["task1_id"]),
                        allowed_task_ids=[str(seeded["task1_id"])],
                        request_text=request,
                    )
                    result = (
                        None,
                        feasibility.confirmable,
                        [(move.session_id, move.to_start) for move in changes.sessions_to_move],
                    )
                except AppError as error:
                    result = (error.code, False, [])
                runs.append((result, (perf_counter() - started) * 1000))
            code, confirmable, moves = runs[-1][0]
            latencies = [latency for _, latency in runs]
            print(
                "74",
                clock,
                "output",
                runs[-1][0],
                "p50_ms",
                round(median(latencies), 2),
                "max_ms",
                round(max(latencies), 2),
            )
            assert code == expected_code
            if expected_code is None:
                assert confirmable
                assert moves == [(str(seeded["t1_session_ids"][0]), at(hours, minutes))]
    finally:
        await engine.dispose()


async def test_issue82_uf6_replaces_stale_success_explanation(tmp_path):
    engine = make_engine(f"sqlite+aiosqlite:///{(tmp_path / 'proposal.db').as_posix()}")
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    factory = session_factory(engine)
    now = datetime(2026, 12, 10, 8, tzinfo=TZ_VN)
    try:
        async with factory() as db:
            seeded = await _seed_edge_case_env(
                db,
                now_ref=now,
                task1_deadline=now.replace(hour=18),
                task1_sessions=[
                    (1, now.replace(hour=9), now.replace(hour=9, minute=30), "scheduled"),
                ],
            )
            owner = seeded["user_id"]
            task_id = seeded["task1_id"]
            proposal = await reschedule_service.create_settings_change_proposal(
                db,
                owner=owner,
                now=now,
                target_task_id=str(task_id),
                allowed_task_ids=[str(task_id)],
                override_availability={
                    "timezone": "Asia/Ho_Chi_Minh",
                    "weekly_rules": [],
                    "date_overrides": [
                        {
                            "date": "2026-12-10",
                            "intervals": [{"start_local": "09:00", "end_local": "18:00"}],
                        },
                    ],
                },
                precomputed_empathy=(
                    "Lịch phù hợp với đề xuất giờ rảnh vừa chuẩn bị.",
                    "tier_3_rule_based",
                ),
            )
            await db.commit()
            assert proposal.status == "pending"
            assert proposal.feasibility.confirmable and not proposal.stale

        async with factory() as db:
            task = await db.get(Task, task_id)
            assert task is not None
            task.revision += 1
            await db.commit()

        async with factory() as db:
            stale = await reschedule_service.get_proposal_detail(
                db,
                user_id=str(owner),
                proposal_id=proposal.proposal_id,
                now=now,
            )
        print(
            "82 UF6",
            proposal.feasibility.status,
            "=>",
            stale.feasibility.model_dump(),
            stale.explanation,
        )
        assert stale.stale
        assert stale.feasibility.status == "conflict"
        assert stale.feasibility.confirmable is False
        assert stale.feasibility.deficit_seconds is None
        assert stale.feasibility.blocking_reasons[0].code == "SOURCE_CHANGED"
        assert stale.explanation != proposal.explanation
    finally:
        await engine.dispose()


async def test_issue82_committed_task_still_blocks_added_availability(env, payload):
    client = env["client"]
    source_start = datetime.fromisoformat(payload["summary"]["time_constraint"]["start_at"])
    day = source_start.date().isoformat()
    payload["summary"]["availability"] = _availability(day, "09:20")
    draft = await ready(env, payload)

    async with env["db"]() as db:
        task = Task(
            user_id=env["owner"],
            title="Lịch cố định",
            time_constraint={"kind": "deadline"},
            status="confirmed",
        )
        db.add(task)
        await db.flush()
        step = Step(
            user_id=env["owner"],
            task_id=task.id,
            title="Họp",
            order_index=0,
            estimated_base_seconds=4200,
            remaining_base_seconds=4200,
            buffer_multiplier=1.0,
            estimate_source="user_confirmed",
        )
        db.add(step)
        await db.flush()
        start = source_start + timedelta(minutes=20)
        finish = source_start + timedelta(minutes=90)
        blocker = Session(
            user_id=env["owner"],
            step_id=step.id,
            scheduled_start=start,
            scheduled_end=finish,
            schedule_revision=1,
            work_seconds=4200,
            rest_seconds=0,
            duration_seconds=4200,
            segments=[{"order_index": 0, "kind": "work", "duration_seconds": 4200}],
        )
        db.add(blocker)
        await db.commit()
        blocker_id = blocker.id

    before = await _candidate(client, draft, manual=True)
    extended = await patch_summary(env, draft, {"availability": _availability(day, "10:30")})
    after = await _candidate(client, extended)
    print("82 fixed block", [r["feasibility"]["deficit_seconds"] for r in (before, after)])
    assert before["feasibility"]["deficit_seconds"] == after["feasibility"]["deficit_seconds"] > 0
    assert after["feasibility"]["status"] == "infeasible"
    assert after["source_summary_revision"] > before["source_summary_revision"]
    assert (
        after["steps"][0]["estimated_base_seconds"] == before["steps"][0]["estimated_base_seconds"]
    )
    async with env["db"]() as db:
        stored = await db.get(Session, blocker_id)
        assert stored is not None
        assert (stored.scheduled_start, stored.scheduled_end, stored.schedule_revision) == (
            start,
            finish,
            1,
        )
