"""Kiểm thử hồi quy Issue #97: is_last_session_of_step cho Step xếp một phần và truyền default_buffer=new_buffer."""

from __future__ import annotations

from datetime import datetime, timedelta, timezone
from typing import Any
from uuid import UUID, uuid4

import pytest
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.database import make_engine, session_factory
from app.models.calendar import CalendarConnection, PlanningContext
from app.models.execution import CheckIn, SessionRun
from app.models.planning import ScheduleVersion as ScheduleVersionRow
from app.models.session import Session as SessionRow
from app.models.settings import Availability as AvailabilityRow
from app.models.step import Step as StepRow
from app.models.task import Task as TaskRow
from app.models.user import User
from app.models.user import UserPreference as UserPreferenceRow
from app.schemas.execution import CheckInResponseRequest
from app.schemas.reschedule import (
    ApproveProposalRequest,
    ContinuationRequest,
    CreateProposalRequest,
    ManualRescheduleEdits,
    ProposalSourceRevisions,
)
from app.services import checkin_service, reschedule_service, run_service
from app.services.reschedule import approval as reschedule_approval
from app.services.reschedule import planner as reschedule_planner

TZ_VN = timezone(timedelta(hours=7))


async def _seed_partial_step_env(
    db: AsyncSession,
    *,
    remaining_base_seconds: int = 3600,
    step_buffer: float = 1.2,
    pref_buffer: float = 1.2,
    decomposition_state: str = "partial",
    unexpanded_scope: str | None = "Phần còn lại chưa xếp hết",
    scheduled_sessions: list[tuple[int, str]] | None = None,
) -> dict[str, Any]:
    """Tạo môi trường User + Preference + Availability + PlanningContext + Task + Step + Sessions."""
    user_id = uuid4()
    task_id = uuid4()
    step_id = uuid4()
    avail_id = uuid4()
    now_ref = datetime(2026, 12, 10, 8, 0, 0, tzinfo=TZ_VN)

    db.add(
        User(
            id=user_id,
            email=f"issue97_{user_id.hex[:8]}@example.com",
            hashed_password="hashed_pw",
            display_name="Nguyễn An",
        )
    )
    await db.flush()

    db.add(
        UserPreferenceRow(
            user_id=user_id,
            revision=1,
            effective_revision=1,
            work_interval_seconds=1500,
            rest_interval_seconds=300,
            micro_task_seconds=120,
            reminder_offsets=[900, 300],
            buffer_multiplier=pref_buffer,
            reminder_style="gentle",
        )
    )
    db.add(
        AvailabilityRow(
            id=avail_id,
            user_id=user_id,
            revision=1,
            timezone="Asia/Ho_Chi_Minh",
            weekly_rules=[
                {"day_of_week": d, "start_local_time": "08:00", "end_local_time": "22:00"}
                for d in range(7)
            ],
            date_overrides=[],
            task_limits=[],
            source="manual",
            confirmed_at=now_ref - timedelta(days=1),
        )
    )
    await db.flush()

    db.add(
        CalendarConnection(
            id=uuid4(),
            user_id=user_id,
            revision=1,
            provider="google",
            account_ref="an@example.com",
            read_calendar_ids=["primary"],
            write_calendar_id="proplan",
            granted_scopes=["https://www.googleapis.com/auth/calendar"],
            connection_state="connected",
            credential_ref="cred_ref",
            last_successful_sync_at=now_ref - timedelta(minutes=10),
        )
    )
    db.add(
        PlanningContext(
            id=uuid4(),
            user_id=user_id,
            revision=1,
            availability_id=avail_id,
            availability_revision=1,
            selected_calendar_ids=["primary"],
            query_start=datetime(2026, 12, 10, 0, 0, 0, tzinfo=TZ_VN),
            query_end=datetime(2026, 12, 24, 0, 0, 0, tzinfo=TZ_VN),
            busy_intervals=[],
            fetched_at=now_ref - timedelta(minutes=5),
            sync_state="ok",
            calendar_errors=[],
            event_snapshots=[],
            coverage_state="complete",
            manual_busy_intervals=[],
            excluded_sources=[],
            selected_calendar_sources=[],
        )
    )
    db.add(
        TaskRow(
            id=task_id,
            user_id=user_id,
            revision=1,
            title="Ôn thi Giải tích",
            description="Làm bài tập tổng hợp",
            scope="3 chương",
            time_constraint={
                "mode": "deadline",
                "at": "2026-12-20T22:00:00+07:00",
                "timezone": "Asia/Ho_Chi_Minh",
            },
            importance=1,
            status="in_progress",
            decomposition_state=decomposition_state,
            unexpanded_scope=unexpanded_scope,
        )
    )
    await db.flush()

    db.add(
        StepRow(
            id=step_id,
            user_id=user_id,
            task_id=task_id,
            revision=1,
            order_index=1,
            title="Giải đề mẫu",
            expected_output="Xong đủ bộ đề",
            estimated_base_seconds=remaining_base_seconds,
            remaining_base_seconds=remaining_base_seconds,
            buffer_multiplier=step_buffer,
            estimate_source="ai",
            status="in_progress",
        )
    )
    await db.flush()

    session_specs = scheduled_sessions or [(1500, "in_progress")]
    session_ids: list[UUID] = []
    cursor = now_ref + timedelta(hours=1)
    for idx, (work_sec, st) in enumerate(session_specs):
        sid = uuid4()
        session_ids.append(sid)
        db.add(
            SessionRow(
                id=sid,
                user_id=user_id,
                step_id=step_id,
                revision=1,
                scheduled_start=cursor + timedelta(hours=idx),
                scheduled_end=cursor + timedelta(hours=idx, seconds=work_sec),
                micro_task_text="Mở đề thi",
                micro_task_seconds=120,
                work_seconds=work_sec,
                rest_seconds=0,
                segments=[{"order_index": 0, "kind": "work", "duration_seconds": work_sec}],
                duration_seconds=work_sec,
                schedule_revision=1,
                status=st,
                start_state="started" if st == "in_progress" else "pending",
                start_decision_due_at=cursor + timedelta(hours=idx, minutes=15),
            )
        )

    db.add(
        ScheduleVersionRow(
            id=uuid4(),
            user_id=user_id,
            version_number=1,
            base_version=None,
            approved_at=now_ref - timedelta(hours=1),
            affected_task_ids=[str(task_id)],
            min_inter_session_gap_seconds=900,
            alarm_sync_state="synced",
        )
    )
    await db.commit()
    return {
        "user_id": user_id,
        "task_id": task_id,
        "step_id": step_id,
        "session_ids": session_ids,
        "now_ref": now_ref,
    }


@pytest.mark.asyncio
async def test_resolve_snapshot_context_partial_vs_full_and_mixed_statuses(
    sqlite_migration: tuple[str, Any],
) -> None:
    """is_last_session_of_step phải là False khi Step mới xếp 1/3 hoặc có phiên skipped, và True khi đủ 3/3."""
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    try:
        # Case 1: Partial step (chỉ có 1 phiên 1500s trên tổng 3600 * 1.2 = 4320s)
        async with sf() as db:
            env = await _seed_partial_step_env(
                db,
                remaining_base_seconds=3600,
                step_buffer=1.2,
                scheduled_sessions=[(1500, "in_progress")],
            )
            s_row = await db.scalar(select(SessionRow).where(SessionRow.id == env["session_ids"][0]))
            assert s_row is not None
            task_id_str, task_title, is_last = await run_service.resolve_session_snapshot_context(
                db, env["user_id"], s_row
            )
            assert task_id_str == str(env["task_id"])
            assert task_title == "Ôn thi Giải tích"
            assert is_last is False

        # Case 2: Full step (2 completed 1500+1500 + 1 active 1320 = 4320 >= 4320)
        async with sf() as db:
            env_full = await _seed_partial_step_env(
                db,
                remaining_base_seconds=3600,
                step_buffer=1.2,
                scheduled_sessions=[
                    (1500, "completed"),
                    (1500, "completed"),
                    (1320, "scheduled"),
                ],
            )
            last_s = await db.scalar(
                select(SessionRow).where(SessionRow.id == env_full["session_ids"][-1])
            )
            assert last_s is not None
            _, _, is_last_full = await run_service.resolve_session_snapshot_context(
                db, env_full["user_id"], last_s
            )
            assert is_last_full is True

        # Case 3: Mixed completed (1500) + skipped (1800) + active (1200) -> work hợp lệ = 2700 < 4320 -> False
        async with sf() as db:
            env_mixed = await _seed_partial_step_env(
                db,
                remaining_base_seconds=3600,
                step_buffer=1.2,
                scheduled_sessions=[
                    (1500, "completed"),
                    (1800, "skipped"),
                    (1200, "in_progress"),
                ],
            )
            cur_s = await db.scalar(
                select(SessionRow).where(SessionRow.id == env_mixed["session_ids"][-1])
            )
            assert cur_s is not None
            _, _, is_last_mixed = await run_service.resolve_session_snapshot_context(
                db, env_mixed["user_id"], cur_s
            )
            assert is_last_mixed is False

        # Case 4: Step có buffer_multiplier=1.5 -> expected=3600*1.5=5400, đã xếp 4320s (< 5400) -> phải là False
        async with sf() as db:
            env_pref = await _seed_partial_step_env(
                db,
                remaining_base_seconds=3600,
                step_buffer=1.5,
                pref_buffer=1.5,
                scheduled_sessions=[
                    (2160, "completed"),
                    (2160, "scheduled"),
                ],
            )
            cur_s = await db.scalar(
                select(SessionRow).where(SessionRow.id == env_pref["session_ids"][-1])
            )
            assert cur_s is not None
            _, _, is_last_pref = await run_service.resolve_session_snapshot_context(
                db, env_pref["user_id"], cur_s
            )
            assert is_last_pref is False
    finally:
        await engine.dispose()


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("estimated", "remaining", "current_buffer", "current_work", "old_buffer", "expected"),
    [
        (3750, 2500, 1.2, 1500, 1.2, False),
        (3750, 2500, 1.2, 3000, 1.2, True),
        (2250, 2250, 1.5, 1499, 1.2, False),
        (2250, 2250, 1.5, 1500, 1.2, True),
        (2250, 2250, 1.5, 1560, 1.2, True),
        (2250, 2250, 1.0, 900, 1.2, False),
    ],
)
async def test_snapshot_uses_remaining_budget_and_historical_buffer(
    sqlite_migration, estimated, remaining, current_buffer, current_work, old_buffer, expected,
):
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    try:
        async with session_factory(engine)() as db:
            env = await _seed_partial_step_env(
                db, remaining_base_seconds=remaining, step_buffer=current_buffer,
                scheduled_sessions=[(1500, "completed"), (current_work, "in_progress")],
            )
            step = await db.get(StepRow, env["step_id"])
            assert step is not None
            step.estimated_base_seconds = estimated
            past = await db.get(SessionRow, env["session_ids"][0])
            current = await db.get(SessionRow, env["session_ids"][1])
            assert past is not None and current is not None
            db.add(SessionRun(
                user_id=env["user_id"], session_id=past.id, device_id="pixel_test",
                started_at=past.scheduled_start, ended_at=past.scheduled_end,
                run_state="closed", active_phase="ended", segment_index=0,
                work_elapsed_seconds=1500, rest_elapsed_seconds=0,
                actual_work_seconds=1500, actual_source="timer_proxy", outcome="completed",
                settings_snapshot={"_step_buffer_multiplier": old_buffer},
            ))
            await db.commit()
            snapshot_metadata = {}
            _, _, is_last = await run_service.resolve_session_snapshot_context(
                db, env["user_id"], current, snapshot_metadata=snapshot_metadata,
            )
            assert is_last is expected
            assert snapshot_metadata["_step_buffer_multiplier"] == current_buffer
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_final_checkin_keeps_step_open_with_unscheduled_remaining_work(sqlite_migration):
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    try:
        async with session_factory(engine)() as db:
            env = await _seed_partial_step_env(
                db, remaining_base_seconds=2500, step_buffer=1.2,
                scheduled_sessions=[(1500, "completed"), (1500, "in_progress")],
            )
            step = await db.get(StepRow, env["step_id"])
            current = await db.get(SessionRow, env["session_ids"][-1])
            assert step is not None and current is not None
            step.estimated_base_seconds = 3750
            now = env["now_ref"] + timedelta(hours=3)
            run = SessionRun(
                user_id=env["user_id"], session_id=current.id, device_id="pixel_test",
                started_at=current.scheduled_start, ended_at=now,
                run_state="closed", active_phase="ended", segment_index=0,
                work_elapsed_seconds=1500, rest_elapsed_seconds=0,
                actual_work_seconds=1500, actual_source="timer_proxy", outcome="completed",
                settings_snapshot={},
            )
            db.add(run)
            await db.flush()
            checkin = CheckIn(user_id=env["user_id"], run_id=run.id, kind="final", asked_at=now)
            db.add(checkin)
            await db.commit()

            work = await reschedule_planner._get_unscheduled_pending_steps_with_work(
                db, env["user_id"], env["task_id"],
            )
            assert [(item.id, seconds) for item, seconds in work] == [(step.id, 1500)]

            await checkin_service.respond_to_checkin(
                db, user_id=str(env["user_id"]), checkin_id=str(checkin.id),
                idempotency_key="complete-only-this-session",
                payload=CheckInResponseRequest(
                    expected_response_revision=0, responded_at=now, session_outcome="completed",
                ),
                now=now,
            )
            await db.refresh(step)
            await db.refresh(current)
            assert current.status == "completed"
            assert step.status == "in_progress"
            assert step.remaining_base_seconds == 2500
            work_after_checkin = await reschedule_planner._get_unscheduled_pending_steps_with_work(
                db, env["user_id"], env["task_id"],
            )
            assert [(item.id, seconds) for item, seconds in work_after_checkin] == [(step.id, 1500)]
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_manual_cancel_budget_stays_covered_after_remaining_session_ends(sqlite_migration):
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    try:
        async with session_factory(engine)() as db:
            env = await _seed_partial_step_env(
                db, remaining_base_seconds=3750, step_buffer=1.2,
                scheduled_sessions=[(1500, "scheduled")] * 3,
            )
            first, last, cancelled = env["session_ids"]
            uid = str(env["user_id"])
            tid = str(env["task_id"])
            now = env["now_ref"]
            revisions = ProposalSourceRevisions(task=1, schedule=1, availability=1, settings=1, calendar=1)
            proposal = await reschedule_service.create_proposal(
                db, user_id=uid, idempotency_key="manual-cancel-one-session", now=now,
                payload=CreateProposalRequest(
                    trigger_reason="user_reschedule", target_task_id=tid, allowed_task_ids=[tid],
                    expected_base_schedule_revision=1, expected_source_revisions=revisions,
                    manual_edits=ManualRescheduleEdits(cancel_session_ids=[str(cancelled)]),
                ),
            )
            await reschedule_service.approve_proposal(
                db, user_id=uid, proposal_id=proposal.proposal_id,
                idempotency_key="approve-cancel-one-session", now=now,
                payload=ApproveProposalRequest(
                    expected_proposal_revision=proposal.proposal_revision,
                    expected_base_schedule_revision=proposal.base_schedule_revision,
                    expected_source_revisions=proposal.source_revisions,
                ),
            )
            step = await db.get(StepRow, env["step_id"])
            assert step is not None and step.remaining_base_seconds == 2500
            assert not await reschedule_planner._get_unscheduled_pending_steps_with_work(
                db, env["user_id"], env["task_id"],
            )

            past = await db.get(SessionRow, first)
            last_session = await db.get(SessionRow, last)
            assert past is not None and last_session is not None
            past.status = "completed"
            await db.flush()
            assert not await reschedule_planner._get_unscheduled_pending_steps_with_work(
                db, env["user_id"], env["task_id"],
            )
            _, _, is_last = await run_service.resolve_session_snapshot_context(
                db, env["user_id"], last_session,
            )
            assert is_last is True
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_approval_continuation_snapshot_respects_unscheduled_step_work(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    """approve_proposal(start_continuation=True) phải đặt is_last_session_of_step đúng theo phần còn chưa xếp."""
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    fixed_now = datetime(2026, 12, 10, 9, 25, 0, tzinfo=TZ_VN)
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or fixed_now)
    monkeypatch.setattr(reschedule_approval, "current_utc_now", lambda now=None: now or fixed_now)

    try:
        # Case A: Partial step -> tổng sau continuation = 1500 + 900 = 2400 < 4320 -> False
        async with sf() as db:
            env = await _seed_partial_step_env(
                db,
                remaining_base_seconds=3600,
                step_buffer=1.2,
                scheduled_sessions=[(1500, "incomplete")],
            )
            src_sess_id = env["session_ids"][0]
            src_sess = await db.scalar(select(SessionRow).where(SessionRow.id == src_sess_id))
            assert src_sess is not None
            src_sess.scheduled_start = fixed_now - timedelta(minutes=25)
            src_sess.scheduled_end = fixed_now
            src_sess.start_state = "started"

            run_id = uuid4()
            db.add(
                SessionRun(
                    id=run_id,
                    user_id=env["user_id"],
                    session_id=src_sess_id,
                    device_id="pixel_test",
                    revision=1,
                    started_at=src_sess.scheduled_start,
                    ended_at=src_sess.scheduled_end,
                    run_state="closed",
                    active_phase="ended",
                    segment_index=0,
                    work_elapsed_seconds=1500,
                    rest_elapsed_seconds=0,
                    actual_work_seconds=1500,
                    actual_source="timer_proxy",
                    outcome="incomplete",
                    checkin_timeout_at=src_sess.scheduled_end + timedelta(minutes=5),
                    dnd_release_at=src_sess.scheduled_end,
                    settings_snapshot={},
                )
            )
            await db.commit()

            revs = ProposalSourceRevisions(
                task=1, schedule=1, availability=1, settings=1, calendar=1
            )
            prop = await reschedule_service.create_proposal(
                db,
                user_id=str(env["user_id"]),
                idempotency_key=f"idem-create-{uuid4().hex}",
                payload=CreateProposalRequest(
                    trigger_reason="checkin_incomplete",
                    target_task_id=str(env["task_id"]),
                    allowed_task_ids=[str(env["task_id"])],
                    expected_base_schedule_revision=1,
                    expected_source_revisions=revs,
                    continuation_request=ContinuationRequest(
                        source_run_id=str(run_id),
                        expected_run_revision=1,
                        additional_work_seconds=900,
                        immediate_continuation=True,
                    ),
                ),
                now=fixed_now,
            )
            approved = await reschedule_service.approve_proposal(
                db,
                user_id=str(env["user_id"]),
                proposal_id=prop.proposal_id,
                idempotency_key=f"idem-approve-{uuid4().hex}",
                payload=ApproveProposalRequest(
                    expected_proposal_revision=prop.proposal_revision,
                    expected_base_schedule_revision=1,
                    expected_source_revisions=prop.source_revisions,
                    start_continuation=True,
                    device_id="pixel_test",
                    event_id=f"evt_{uuid4().hex}",
                    expected_source_run_revision=1,
                ),
                now=fixed_now,
            )
            assert approved.continuation_run is not None
            snap_session = approved.continuation_run.settings_snapshot.session
            assert snap_session is not None
            assert snap_session.is_last_session_of_step is False

        # Case B: Full step -> tổng sau continuation = 1500 + 660 = 2160 >= 1800*1.2 -> True
        async with sf() as db:
            env_full = await _seed_partial_step_env(
                db,
                remaining_base_seconds=1800,
                step_buffer=1.2,
                decomposition_state="complete",
                unexpanded_scope=None,
                scheduled_sessions=[(1500, "incomplete")],
            )
            src_sess_id = env_full["session_ids"][0]
            src_sess = await db.scalar(select(SessionRow).where(SessionRow.id == src_sess_id))
            assert src_sess is not None
            src_sess.scheduled_start = fixed_now - timedelta(minutes=25)
            src_sess.scheduled_end = fixed_now
            src_sess.start_state = "started"

            run_id_full = uuid4()
            db.add(
                SessionRun(
                    id=run_id_full,
                    user_id=env_full["user_id"],
                    session_id=src_sess_id,
                    device_id="pixel_test",
                    revision=1,
                    started_at=src_sess.scheduled_start,
                    ended_at=src_sess.scheduled_end,
                    run_state="closed",
                    active_phase="ended",
                    segment_index=0,
                    work_elapsed_seconds=1500,
                    rest_elapsed_seconds=0,
                    actual_work_seconds=1500,
                    actual_source="timer_proxy",
                    outcome="incomplete",
                    checkin_timeout_at=src_sess.scheduled_end + timedelta(minutes=5),
                    dnd_release_at=src_sess.scheduled_end,
                    settings_snapshot={},
                )
            )
            await db.commit()

            revs = ProposalSourceRevisions(
                task=1, schedule=1, availability=1, settings=1, calendar=1
            )
            prop_full = await reschedule_service.create_proposal(
                db,
                user_id=str(env_full["user_id"]),
                idempotency_key=f"idem-create-full-{uuid4().hex}",
                payload=CreateProposalRequest(
                    trigger_reason="checkin_incomplete",
                    target_task_id=str(env_full["task_id"]),
                    allowed_task_ids=[str(env_full["task_id"])],
                    expected_base_schedule_revision=1,
                    expected_source_revisions=revs,
                    continuation_request=ContinuationRequest(
                        source_run_id=str(run_id_full),
                        expected_run_revision=1,
                        additional_work_seconds=660,
                        immediate_continuation=True,
                    ),
                ),
                now=fixed_now,
            )
            approved_full = await reschedule_service.approve_proposal(
                db,
                user_id=str(env_full["user_id"]),
                proposal_id=prop_full.proposal_id,
                idempotency_key=f"idem-approve-full-{uuid4().hex}",
                payload=ApproveProposalRequest(
                    expected_proposal_revision=prop_full.proposal_revision,
                    expected_base_schedule_revision=1,
                    expected_source_revisions=prop_full.source_revisions,
                    start_continuation=True,
                    device_id="pixel_test",
                    event_id=f"evt_{uuid4().hex}",
                    expected_source_run_revision=1,
                ),
                now=fixed_now,
            )
            assert approved_full.continuation_run is not None
            snap_session_full = approved_full.continuation_run.settings_snapshot.session
            assert snap_session_full is not None
            assert snap_session_full.is_last_session_of_step is True
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_buffer_multiplier_propagation_and_expand_next_horizon_rollback(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    """Truyền default_buffer=new_buffer qua cả 3 call site (1.2->1.5, 1.5->1.0 và sau db.rollback())."""
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    orig_fn = reschedule_planner._get_unscheduled_pending_steps_with_work
    recorded_default_buffers: list[float | None] = []

    async def _spy_unscheduled(
        db_arg: AsyncSession,
        owner_arg: UUID,
        task_id_arg: UUID,
        *,
        default_buffer: float = 1.2,
    ) -> list[tuple[StepRow, int]]:
        recorded_default_buffers.append(default_buffer)
        return await orig_fn(db_arg, owner_arg, task_id_arg, default_buffer=default_buffer)

    monkeypatch.setattr(reschedule_planner, "_get_unscheduled_pending_steps_with_work", _spy_unscheduled)

    try:
        # Case A: buffer tăng 1.2 -> 1.5, kiểm tra truyền default_buffer=1.5 và tạo thêm 1080s
        async with sf() as db:
            env = await _seed_partial_step_env(
                db,
                remaining_base_seconds=3600,
                step_buffer=1.5,
                pref_buffer=1.2,
                decomposition_state="partial",
                unexpanded_scope=None,
                scheduled_sessions=[(2160, "scheduled"), (2160, "scheduled")],
            )
            recorded_default_buffers.clear()
            _, _, changes_up, _, _ = await reschedule_planner._build_normal_proposal_plan(
                db,
                env["user_id"],
                calc_now=env["now_ref"],
                trigger_reason="expand_next_horizon",
                target_task_id=str(env["task_id"]),
                allowed_task_ids=None,
                request_text=None,
                override_preferences={"buffer_multiplier": 1.5},
            )
            assert recorded_default_buffers and all(b == 1.5 for b in recorded_default_buffers)
            added_up_work = sum(a.after.work_seconds for a in changes_up.sessions_to_add)
            assert added_up_work == 1080

        # Case B: buffer giảm 1.5 -> 1.0, kiểm tra truyền default_buffer=1.0 và expected=3600 <= 4000
        async with sf() as db:
            env_down = await _seed_partial_step_env(
                db,
                remaining_base_seconds=3600,
                step_buffer=1.0,
                pref_buffer=1.5,
                decomposition_state="partial",
                unexpanded_scope=None,
                scheduled_sessions=[(2000, "scheduled"), (2000, "scheduled")],
            )
            recorded_default_buffers.clear()
            with pytest.raises(Exception) as exc_info:
                await reschedule_planner._build_normal_proposal_plan(
                    db,
                    env_down["user_id"],
                    calc_now=env_down["now_ref"],
                    trigger_reason="expand_next_horizon",
                    target_task_id=str(env_down["task_id"]),
                    allowed_task_ids=None,
                    request_text=None,
                    override_preferences={"buffer_multiplier": 1.0},
                )
            assert recorded_default_buffers and all(b == 1.0 for b in recorded_default_buffers)
            assert getattr(exc_info.value, "code", None) == "INVALID_STATE_TRANSITION"

        # Case C: target_task_id=None + _extend_planning_context_if_needed gọi db.rollback()
        # Kiểm tra cả call site 1 (scan candidate tasks) và call site 3 (reload sau rollback)
        async with sf() as db:
            env_rb = await _seed_partial_step_env(
                db,
                remaining_base_seconds=3600,
                step_buffer=1.5,
                pref_buffer=1.2,
                decomposition_state="partial",
                unexpanded_scope=None,
                scheduled_sessions=[(2160, "scheduled"), (2160, "scheduled")],
            )

            async def _fake_extend_with_rollback(
                db_arg: AsyncSession, owner_arg: UUID, *args: Any, **kwargs: Any
            ) -> Any:
                await db_arg.rollback()
                return await db_arg.scalar(
                    select(PlanningContext).where(PlanningContext.user_id == owner_arg)
                )

            monkeypatch.setattr(
                reschedule_planner, "_extend_planning_context_if_needed", _fake_extend_with_rollback
            )
            recorded_default_buffers.clear()
            _, _, changes_rb, _, _ = await reschedule_planner._build_normal_proposal_plan(
                db,
                env_rb["user_id"],
                calc_now=env_rb["now_ref"],
                trigger_reason="expand_next_horizon",
                target_task_id=None,
                allowed_task_ids=None,
                request_text=None,
                override_preferences={"buffer_multiplier": 1.5},
            )
            assert len(recorded_default_buffers) >= 2
            assert all(b == 1.5 for b in recorded_default_buffers)
            added_rb_work = sum(a.after.work_seconds for a in changes_rb.sessions_to_add)
            assert added_rb_work == 1080
    finally:
        await engine.dispose()


@pytest.mark.asyncio
@pytest.mark.parametrize(("seconds", "missing"), [(1025, 60), (1026, 0), (1080, 0)])
async def test_legacy_checkin_only_rounds_remaining_work(seconds, missing):
    """15 phút × 0,95 × 1,2 đã xếp đủ ở 1.026 giây, kể cả trước khi làm tròn."""
    engine = make_engine("sqlite+aiosqlite:///:memory:")
    try:
        async with engine.begin() as conn:
            await conn.run_sync(User.metadata.create_all)
        async with session_factory(engine)() as db:
            env = await _seed_partial_step_env(
                db, remaining_base_seconds=900, step_buffer=1.2,
                scheduled_sessions=[(seconds, "in_progress")],
            )
            step = await db.get(StepRow, env["step_id"])
            current = await db.get(SessionRow, env["session_ids"][0])
            assert step is not None and current is not None
            step.estimation_basis = {"pace_multiplier": 0.95}
            owner = env["user_id"]
            await db.commit()
            _, _, last = await run_service.resolve_session_snapshot_context(db, owner, current)
            assert last == (missing == 0)
            work = await reschedule_planner._get_unscheduled_pending_steps_with_work(
                db, owner, env["task_id"],
            )
            assert sum(value for _, value in work) == missing
            now = env["now_ref"] + timedelta(hours=3)
            run = SessionRun(
                user_id=owner, session_id=current.id, device_id="qa-222",
                started_at=current.scheduled_start, ended_at=now, run_state="closed",
                active_phase="ended", segment_index=0, work_elapsed_seconds=seconds,
                rest_elapsed_seconds=0, actual_work_seconds=seconds, actual_source="timer_proxy",
                outcome="completed", settings_snapshot={},
            )
            db.add(run)
            await db.flush()
            checkin = CheckIn(user_id=owner, run_id=run.id, kind="final", asked_at=now)
            db.add(checkin)
            await db.commit()
            await checkin_service.respond_to_checkin(
                db, user_id=str(owner), checkin_id=str(checkin.id),
                idempotency_key="complete-legacy-session",
                payload=CheckInResponseRequest(
                    expected_response_revision=0, responded_at=now, session_outcome="completed",
                ),
                now=now,
            )
            await db.refresh(step)
            await db.refresh(current)
            assert current.status == "completed" and current.work_seconds == seconds
            assert step.status == ("in_progress" if missing else "completed")
            assert step.remaining_base_seconds == (900 if missing else 0)
    finally:
        await engine.dispose()
