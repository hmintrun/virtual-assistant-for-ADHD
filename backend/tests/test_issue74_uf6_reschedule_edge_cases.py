"""Kiểm thử hồi quy Issue #74: Edge cases UF6 Reschedule (manual_edits cascade & user_reschedule request_text)."""

from __future__ import annotations

import time
from datetime import datetime, timedelta, timezone
from typing import Any
from uuid import UUID, uuid4

import pytest
from sqlalchemy import func, select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.database import make_engine, session_factory
from app.core.errors import AppError
from app.models.calendar import CalendarConnection, PlanningContext
from app.models.planning import ScheduleVersion as ScheduleVersionRow
from app.models.schedule_proposal import RescheduleProposal
from app.models.session import Session as SessionRow
from app.models.settings import Availability as AvailabilityRow
from app.models.step import Step as StepRow
from app.models.task import Task as TaskRow
from app.models.user import User
from app.models.user import UserPreference as UserPreferenceRow
from app.schemas.reschedule import (
    ApproveProposalRequest,
    ManualRescheduleEdits,
    ManualSessionMoveRequest,
    ProposalSourceRevisions,
)
from app.services import reschedule_service
from app.services.reschedule import planner as reschedule_planner

TZ_VN = timezone(timedelta(hours=7))


async def _seed_edge_case_env(
    db: AsyncSession,
    *,
    now_ref: datetime,
    task1_deadline: datetime,
    weekly_rules: list[dict[str, Any]] | None = None,
    task1_sessions: list[tuple[int, datetime, datetime, str]] | None = None,
    task2_sessions: list[tuple[int, datetime, datetime, str]] | None = None,
) -> dict[str, Any]:
    """Tạo môi trường 2 task (T1 mục tiêu nhiều Step/Session, T2 cố định xen kẽ)."""
    user_id = uuid4()
    task1_id = uuid4()
    task2_id = uuid4()
    avail_id = uuid4()

    db.add(
        User(
            id=user_id,
            email=f"issue74_{user_id.hex[:8]}@example.com",
            hashed_password="hashed_pw",
            display_name="Doãn Thành",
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
            micro_task_seconds=0,
            reminder_offsets=[900, 300],
            buffer_multiplier=1.2,
            reminder_style="gentle",
        )
    )
    rules = weekly_rules or [
        {"day_of_week": d, "start_local_time": "08:00", "end_local_time": "22:00"}
        for d in range(7)
    ]
    db.add(
        AvailabilityRow(
            id=avail_id,
            user_id=user_id,
            revision=1,
            timezone="Asia/Ho_Chi_Minh",
            weekly_rules=rules,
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
            account_ref="thanh@example.com",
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
            query_start=now_ref.replace(hour=0, minute=0, second=0, microsecond=0),
            query_end=now_ref.replace(hour=0, minute=0, second=0, microsecond=0) + timedelta(days=14),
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
            id=task1_id,
            user_id=user_id,
            revision=1,
            title="Hoàn thiện đề cương",
            description="Đề cương nghiên cứu",
            scope="2 bước",
            time_constraint={
                "mode": "deadline",
                "at": task1_deadline.astimezone(TZ_VN).isoformat(),
                "timezone": "Asia/Ho_Chi_Minh",
            },
            importance=1,
            status="in_progress",
            decomposition_state="complete",
            unexpanded_scope=None,
        )
    )
    db.add(
        TaskRow(
            id=task2_id,
            user_id=user_id,
            revision=1,
            title="Học ngoại ngữ cố định",
            description="Lịch cố định không đổi",
            scope="1 bước",
            time_constraint={
                "mode": "deadline",
                "at": (task1_deadline + timedelta(days=2)).astimezone(TZ_VN).isoformat(),
                "timezone": "Asia/Ho_Chi_Minh",
            },
            importance=2,
            status="pending",
            decomposition_state="complete",
            unexpanded_scope=None,
        )
    )
    await db.flush()

    t1_step_map: dict[int, UUID] = {}
    for ord_idx in {s[0] for s in (task1_sessions or [])}:
        sid = uuid4()
        t1_step_map[ord_idx] = sid
        db.add(
            StepRow(
                id=sid,
                user_id=user_id,
                task_id=task1_id,
                revision=1,
                order_index=ord_idx,
                title=f"Bước {ord_idx}",
                expected_output=f"Xong bước {ord_idx}",
                estimated_base_seconds=1800,
                remaining_base_seconds=1800,
                buffer_multiplier=1.0,
                estimate_source="ai",
                status="pending",
            )
        )
    t2_step_id = uuid4()
    if task2_sessions:
        db.add(
            StepRow(
                id=t2_step_id,
                user_id=user_id,
                task_id=task2_id,
                revision=1,
                order_index=1,
                title="Bước T2",
                expected_output="Xong T2",
                estimated_base_seconds=1800,
                remaining_base_seconds=1800,
                buffer_multiplier=1.0,
                estimate_source="ai",
                status="pending",
            )
        )
    await db.flush()

    t1_session_ids: list[UUID] = []
    for ord_idx, st_dt, en_dt, status_val in task1_sessions or []:
        sess_id = uuid4()
        t1_session_ids.append(sess_id)
        dur = int((en_dt - st_dt).total_seconds())
        db.add(
            SessionRow(
                id=sess_id,
                user_id=user_id,
                step_id=t1_step_map[ord_idx],
                revision=1,
                scheduled_start=st_dt,
                scheduled_end=en_dt,
                micro_task_text="Khởi động",
                micro_task_seconds=0,
                work_seconds=dur,
                rest_seconds=0,
                segments=[{"order_index": 0, "kind": "work", "duration_seconds": dur}],
                duration_seconds=dur,
                schedule_revision=1,
                status=status_val,
                start_state="started" if status_val == "in_progress" else "pending",
                start_decision_due_at=st_dt + timedelta(minutes=15),
            )
        )

    t2_session_ids: list[UUID] = []
    for _, st_dt, en_dt, status_val in task2_sessions or []:
        sess_id = uuid4()
        t2_session_ids.append(sess_id)
        dur = int((en_dt - st_dt).total_seconds())
        db.add(
            SessionRow(
                id=sess_id,
                user_id=user_id,
                step_id=t2_step_id,
                revision=1,
                scheduled_start=st_dt,
                scheduled_end=en_dt,
                micro_task_text="Học bài",
                micro_task_seconds=0,
                work_seconds=dur,
                rest_seconds=0,
                segments=[{"order_index": 0, "kind": "work", "duration_seconds": dur}],
                duration_seconds=dur,
                schedule_revision=1,
                status=status_val,
                start_state="pending",
                start_decision_due_at=st_dt + timedelta(minutes=15),
            )
        )

    db.add(
        ScheduleVersionRow(
            id=uuid4(),
            user_id=user_id,
            version_number=1,
            base_version=None,
            approved_at=now_ref - timedelta(hours=1),
            affected_task_ids=[str(task1_id), str(task2_id)],
            min_inter_session_gap_seconds=900,
            alarm_sync_state="synced",
        )
    )
    await db.commit()
    return {
        "user_id": user_id,
        "task1_id": task1_id,
        "task2_id": task2_id,
        "t1_session_ids": t1_session_ids,
        "t2_session_ids": t2_session_ids,
    }


@pytest.mark.asyncio
async def test_manual_session_move_cascades_later_same_task_sessions_and_preserves_hard_blocks(
    sqlite_migration: tuple[str, Any],
) -> None:
    """Dời S1 đè lên/vượt qua S2 (cùng Step) & S3 (Step 2) phải tự động cascade hợp lệ, giữ gap >= 900s."""
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)
    now_ref = datetime(2026, 12, 10, 8, 0, 0, tzinfo=TZ_VN)

    try:
        # Case 1: S1 (09:00-09:30, Step 1), S2 (10:00-10:30, Step 1), S3 (11:00-11:30, Step 2)
        # User dời S1 -> 11:15-11:45 (đè và vượt cả S2 lẫn S3) => S2 & S3 tự dời nối tiếp giữ gap >= 15p!
        async with sf() as db:
            env = await _seed_edge_case_env(
                db,
                now_ref=now_ref,
                task1_deadline=datetime(2026, 12, 10, 18, 0, 0, tzinfo=TZ_VN),
                task1_sessions=[
                    (1, datetime(2026, 12, 10, 9, 0, tzinfo=TZ_VN), datetime(2026, 12, 10, 9, 30, tzinfo=TZ_VN), "scheduled"),
                    (1, datetime(2026, 12, 10, 10, 0, tzinfo=TZ_VN), datetime(2026, 12, 10, 10, 30, tzinfo=TZ_VN), "scheduled"),
                    (2, datetime(2026, 12, 10, 11, 0, tzinfo=TZ_VN), datetime(2026, 12, 10, 11, 30, tzinfo=TZ_VN), "scheduled"),
                ],
                # Task 2 cố định lúc 12:00-12:30 -> S2/S3 phải né T2 và không bao giờ đụng T2!
                task2_sessions=[
                    (1, datetime(2026, 12, 10, 12, 0, tzinfo=TZ_VN), datetime(2026, 12, 10, 12, 30, tzinfo=TZ_VN), "scheduled"),
                ],
            )
            s1, s2, s3 = env["t1_session_ids"]
            t0 = time.perf_counter()
            _, _, changes, feas, _ = await reschedule_planner._build_normal_proposal_plan(
                db,
                env["user_id"],
                calc_now=now_ref,
                trigger_reason="user_reschedule",
                target_task_id=str(env["task1_id"]),
                allowed_task_ids=[str(env["task1_id"])],
                request_text=None,
                manual_edits=ManualRescheduleEdits(
                    session_moves=[
                        ManualSessionMoveRequest(
                            session_id=str(s1),
                            target_start=datetime(2026, 12, 10, 11, 15, tzinfo=TZ_VN),
                        )
                    ]
                ),
            )
            elapsed_ms = (time.perf_counter() - t0) * 1000.0
            assert elapsed_ms < 300.0, f"Runtime quá chậm: {elapsed_ms:.1f}ms"
            assert feas.status == "feasible"
            assert feas.confirmable is True
            assert feas.blocking_reasons == []

            moved = {UUID(m.session_id): (m.to_start, m.to_end) for m in changes.sessions_to_move}
            assert s1 in moved and s2 in moved and s3 in moved
            # T1 không bao giờ đụng T2 (12:00-12:30 ± 15p)
            t2_s = datetime(2026, 12, 10, 12, 0, tzinfo=TZ_VN)
            t2_e = datetime(2026, 12, 10, 12, 30, tzinfo=TZ_VN)
            for sid in (s1, s2, s3):
                ms, me = moved[sid]
                assert me + timedelta(minutes=15) <= t2_s or t2_e + timedelta(minutes=15) <= ms
            # Đảm bảo thứ tự S1 -> S2 -> S3 và gap >= 900s
            assert moved[s1][1] + timedelta(minutes=15) <= moved[s2][0]
            assert moved[s2][1] + timedelta(minutes=15) <= moved[s3][0]

        # Case 2: Bảo toàn hard block khi cố dời Step 2 (S3) TRƯỚC Step 1 chưa dời (S1), hoặc đè Task khác, hoặc quá khứ
        async with sf() as db:
            env_hb = await _seed_edge_case_env(
                db,
                now_ref=now_ref,
                task1_deadline=datetime(2026, 12, 10, 15, 0, 0, tzinfo=TZ_VN),
                task1_sessions=[
                    (1, datetime(2026, 12, 10, 10, 0, tzinfo=TZ_VN), datetime(2026, 12, 10, 10, 30, tzinfo=TZ_VN), "scheduled"),
                    (2, datetime(2026, 12, 10, 11, 0, tzinfo=TZ_VN), datetime(2026, 12, 10, 11, 30, tzinfo=TZ_VN), "scheduled"),
                ],
                task2_sessions=[
                    (1, datetime(2026, 12, 10, 13, 0, tzinfo=TZ_VN), datetime(2026, 12, 10, 13, 30, tzinfo=TZ_VN), "scheduled"),
                ],
            )
            s1_hb, s2_hb = env_hb["t1_session_ids"]

            # 2a. Step 2 dời lên 09:00 (trước Step 1 đang ở 10:00) -> STEP_ORDER_VIOLATION
            _, _, _, feas_ord, _ = await reschedule_planner._build_normal_proposal_plan(
                db,
                env_hb["user_id"],
                calc_now=now_ref,
                trigger_reason="user_reschedule",
                target_task_id=str(env_hb["task1_id"]),
                allowed_task_ids=[str(env_hb["task1_id"])],
                request_text=None,
                manual_edits=ManualRescheduleEdits(
                    session_moves=[
                        ManualSessionMoveRequest(
                            session_id=str(s2_hb),
                            target_start=datetime(2026, 12, 10, 9, 0, tzinfo=TZ_VN),
                        )
                    ]
                ),
            )
            assert feas_ord.status == "infeasible"
            assert any(r.code == "STEP_ORDER_VIOLATION" for r in feas_ord.blocking_reasons)

            # 2b. Dời sát quá khứ (< now + 2m) & vượt deadline & đè Task 2
            _, _, _, feas_multi, _ = await reschedule_planner._build_normal_proposal_plan(
                db,
                env_hb["user_id"],
                calc_now=now_ref,
                trigger_reason="user_reschedule",
                target_task_id=str(env_hb["task1_id"]),
                allowed_task_ids=[str(env_hb["task1_id"])],
                request_text=None,
                manual_edits=ManualRescheduleEdits(
                    session_moves=[
                        ManualSessionMoveRequest(
                            session_id=str(s1_hb),
                            target_start=now_ref + timedelta(minutes=1),
                        ),
                        ManualSessionMoveRequest(
                            session_id=str(s2_hb),
                            target_start=datetime(2026, 12, 10, 14, 45, tzinfo=TZ_VN),
                        ),
                    ]
                ),
            )
            codes = {r.code for r in feas_multi.blocking_reasons}
            assert "PAST_SESSION" in codes
            assert "DEADLINE_EXCEEDED" in codes
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_user_reschedule_request_text_honors_clock_cascades_without_spurious_30m_shift(
    sqlite_migration: tuple[str, Any],
) -> None:
    """request_text đặt giờ tường minh hoặc theo buổi không được bị fallback +30p đẩy sai các phiên hợp lệ."""
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)
    now_ref = datetime(2026, 12, 10, 8, 0, 0, tzinfo=TZ_VN)

    try:
        # Case 1: S1 (09:00-09:30), S2 (10:15-10:45), S3 (16:00-16:30)
        # User: "Đổi sang 10:00" -> S1 vào 10:00-10:30, S2 cascade 10:45-11:15 (gap 15p),
        # S3 (16:00) ĐÃ hợp lệ & >= cursor (11:30) nên GIỮ NGUYÊN 16:00, không bị đẩy vô cớ thành 16:30!
        async with sf() as db:
            env = await _seed_edge_case_env(
                db,
                now_ref=now_ref,
                task1_deadline=datetime(2026, 12, 10, 16, 30, 0, tzinfo=TZ_VN),
                task1_sessions=[
                    (1, datetime(2026, 12, 10, 9, 0, tzinfo=TZ_VN), datetime(2026, 12, 10, 9, 30, tzinfo=TZ_VN), "scheduled"),
                    (1, datetime(2026, 12, 10, 10, 15, tzinfo=TZ_VN), datetime(2026, 12, 10, 10, 45, tzinfo=TZ_VN), "scheduled"),
                    (2, datetime(2026, 12, 10, 16, 0, tzinfo=TZ_VN), datetime(2026, 12, 10, 16, 30, tzinfo=TZ_VN), "scheduled"),
                ],
                # T2 cố định xen kẽ ở 11:00-11:30 -> S2 phải né sang sau 11:45
                task2_sessions=[
                    (1, datetime(2026, 12, 10, 11, 0, tzinfo=TZ_VN), datetime(2026, 12, 10, 11, 30, tzinfo=TZ_VN), "scheduled"),
                ],
            )
            s1, s2, _s3 = env["t1_session_ids"]
            _, _, changes, feas, _ = await reschedule_planner._build_normal_proposal_plan(
                db,
                env["user_id"],
                calc_now=now_ref,
                trigger_reason="user_reschedule",
                target_task_id=str(env["task1_id"]),
                allowed_task_ids=[str(env["task1_id"])],
                request_text="Đổi sang 10:00",
            )
            assert feas.status == "feasible"
            moved = {UUID(m.session_id): (m.to_start, m.to_end) for m in changes.sessions_to_move}
            assert moved[s1][0] == datetime(2026, 12, 10, 10, 0, tzinfo=TZ_VN)
            # S2 né T2 (11:00-11:30) + gap 15p -> 11:45-12:15
            assert moved[s2][0] == datetime(2026, 12, 10, 11, 45, tzinfo=TZ_VN)
            # S3 không bị đẩy sang 16:30 (lệch deadline 16:30)!
            assert _s3 not in moved

        # Case 2: Request theo buổi không có giờ tường minh ("Đổi sang buổi sáng", calc_now=07:30)
        # Khi S1 đang ở 14:00 -> phải kéo về sáng từ task_cursor (09:00), không bị fallback 14:00 + 30p = 14:30!
        async with sf() as db:
            calc_now_am = datetime(2026, 12, 10, 7, 30, 0, tzinfo=TZ_VN)
            env_am = await _seed_edge_case_env(
                db,
                now_ref=calc_now_am,
                task1_deadline=datetime(2026, 12, 10, 18, 0, 0, tzinfo=TZ_VN),
                weekly_rules=[
                    {"day_of_week": d, "start_local_time": "09:00", "end_local_time": "17:00"}
                    for d in range(7)
                ],
                task1_sessions=[
                    (1, datetime(2026, 12, 10, 14, 0, tzinfo=TZ_VN), datetime(2026, 12, 10, 14, 30, tzinfo=TZ_VN), "scheduled"),
                ],
            )
            s1_am = env_am["t1_session_ids"][0]
            _, _, changes_am, feas_am, _ = await reschedule_planner._build_normal_proposal_plan(
                db,
                env_am["user_id"],
                calc_now=calc_now_am,
                trigger_reason="user_reschedule",
                target_task_id=str(env_am["task1_id"]),
                allowed_task_ids=[str(env_am["task1_id"])],
                request_text="Đổi sang buổi sáng",
            )
            assert feas_am.status == "feasible"
            moved_am = {UUID(m.session_id): m.to_start for m in changes_am.sessions_to_move}
            assert moved_am[s1_am] == datetime(2026, 12, 10, 9, 0, tzinfo=TZ_VN)
    finally:
        await engine.dispose()


@pytest.mark.asyncio
@pytest.mark.parametrize("mode", ["natural", "no-op", "manual", "manual_conflict", "manual_cancel_only"])
async def test_explicit_clock_respects_daily_cap_and_omits_noop(mode):
    engine = make_engine("sqlite+aiosqlite:///:memory:")
    async with engine.begin() as conn:
        await conn.run_sync(User.metadata.create_all)
    try:
        async with session_factory(engine)() as db:
            now = datetime(2026, 12, 10, 8, tzinfo=TZ_VN)
            morning = now.replace(hour=9)
            next_afternoon = now.replace(hour=14) + timedelta(days=1)
            duration = timedelta(minutes=30)
            env = await _seed_edge_case_env(
                db, now_ref=now, task1_deadline=now + timedelta(days=3),
                task1_sessions=[
                    (1, morning, morning + duration, "scheduled"),
                    (2, next_afternoon, next_afternoon + duration, "scheduled"),
                ],
            )
            task_id = env["task1_id"]
            first, second = env["t1_session_ids"]
            target = str(task_id)
            if mode != "no-op":
                task = await db.get(TaskRow, task_id)
                assert task is not None
                task.extra_requirements = ["Tối đa 30 phút/ngày"]
                await db.commit()
            manual = None
            if mode in ("manual", "manual_conflict"):
                moves = [
                    ManualSessionMoveRequest(session_id=str(first), target_start=next_afternoon.replace(hour=10))
                ]
                if mode == "manual_conflict":
                    moves.append(
                        ManualSessionMoveRequest(session_id=str(second), target_start=next_afternoon)
                    )
                manual = ManualRescheduleEdits(session_moves=moves)
            elif mode == "manual_cancel_only":
                manual = ManualRescheduleEdits(cancel_session_ids=[str(second)])
            if mode == "no-op":
                with pytest.raises(AppError) as exc:
                    await reschedule_planner._build_normal_proposal_plan(
                        db, env["user_id"], calc_now=now, trigger_reason="user_reschedule",
                        target_task_id=target, allowed_task_ids=[target],
                        request_text="Đổi sang 09:00",
                    )
                assert exc.value.code == "INVALID_STATE_TRANSITION"
                revisions = ProposalSourceRevisions(task=1, schedule=1, availability=1, settings=1, calendar=1)
                legacy = RescheduleProposal(
                    user_id=env["user_id"], target_task_id=task_id, trigger_reason="user_reschedule",
                    allowed_task_ids=[target], affected_task_ids=[],
                    base_schedule_revision=1, source_revisions=revisions.model_dump(mode="json"),
                    proposed_changes={"sessions_to_move": [{
                        "session_id": str(first),
                        "from_start": morning.isoformat(),
                        "from_end": (morning + duration).isoformat(),
                        "to_start": morning.isoformat(),
                        "to_end": (morning + duration).isoformat(),
                        "reason": "user_reschedule",
                    }]},
                    feasibility={"status": "feasible", "confirmable": True},
                    explanation="Lịch hiện tại", created_at=now, updated_at=now,
                )
                db.add(legacy)
                await db.commit()
                with pytest.raises(AppError) as approval_error:
                    await reschedule_service.approve_proposal(
                        db, user_id=str(env["user_id"]), proposal_id=str(legacy.id),
                        idempotency_key="approve-old-empty-proposal", now=now,
                        payload=ApproveProposalRequest(
                            expected_proposal_revision=1, expected_base_schedule_revision=1,
                            expected_source_revisions=revisions,
                        ),
                    )
                assert approval_error.value.code == "PLAN_NOT_CONFIRMABLE"
                assert await db.scalar(select(func.max(ScheduleVersionRow.version_number))) == 1
                return
            _, _, changes, feasibility, _ = await reschedule_planner._build_normal_proposal_plan(
                db, env["user_id"], calc_now=now, trigger_reason="user_reschedule",
                target_task_id=target, allowed_task_ids=[target], manual_edits=manual,
                request_text="Đổi sang 10:00 ngày mai" if mode == "natural" else None,
            )
            if mode == "manual_cancel_only":
                assert feasibility.confirmable
                assert not changes.sessions_to_move
                assert [item.session_id for item in changes.sessions_to_cancel] == [str(second)]
            elif mode == "manual_conflict":
                assert not feasibility.confirmable
                assert any(r.code == "MAX_DAILY_WORK_EXCEEDED" for r in feasibility.blocking_reasons)
            else:
                assert feasibility.confirmable
                proposed = {UUID(move.session_id): move.to_start.astimezone(TZ_VN)
                            for move in changes.sessions_to_move}
                assert proposed[first] == next_afternoon.replace(hour=10)
                assert proposed[second].date() > proposed[first].date()
    finally:
        await engine.dispose()
