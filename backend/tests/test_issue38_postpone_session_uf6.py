"""Kiểm thử Issue #38: Check-in `postpone_session` tạo phiên bù qua UF6 & bảo vệ stale-approval."""

from __future__ import annotations

from datetime import UTC, date, datetime, timedelta, timezone
from typing import Any
from uuid import UUID, uuid4

import httpx
import pytest
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.api.deps import get_current_user
from app.core.database import get_db, make_engine, session_factory
from app.main import app
from app.models.calendar import CalendarConnection, CalendarSyncJob, PlanningContext
from app.models.execution import SessionRun
from app.models.planning import ScheduleVersion as ScheduleVersionRow
from app.models.session import Session as SessionRow
from app.models.settings import Availability as AvailabilityRow
from app.models.step import Step as StepRow
from app.models.system import Reminder
from app.models.task import Task as TaskRow
from app.models.user import User
from app.models.user import UserPreference as UserPreferenceRow
from app.schemas.user import CurrentUser
from app.services import reschedule_service, run_service

TZ_VN = timezone(timedelta(hours=7))


def _auth_headers(user_id: UUID, idem_key: str | None = None) -> dict[str, str]:
    app.dependency_overrides[get_current_user] = lambda: CurrentUser(
        user_id=str(user_id),
        email=f"issue38_{user_id.hex[:8]}@example.com",
        display_name="Nguyễn Bảo An",
        is_active=True,
    )
    headers = {"Authorization": f"Bearer test-token-{user_id.hex[:8]}"}
    if idem_key:
        headers["Idempotency-Key"] = idem_key
    return headers


async def _seed_postpone_env(
    db: AsyncSession,
    *,
    single_session: bool = False,
    with_evening_session: bool = False,
    with_step2_session: bool = False,
    with_other_task: bool = False,
    task_deadline: datetime | None = None,
    nullable_micro_seconds: bool = False,
) -> dict[str, Any]:
    user_id = uuid4()
    task1_id = uuid4()
    step1_id = uuid4()
    step2_id = uuid4()
    sess1_id = uuid4()
    sess2_id = uuid4()
    sess3_id = uuid4()
    sess_step2_id = uuid4()
    run1_id = uuid4()
    task2_id = uuid4()
    task2_step_id = uuid4()
    sess_other_id = uuid4()

    t_sess1_start = datetime(2026, 11, 2, 14, 0, 0, tzinfo=TZ_VN)
    t_sess1_end = datetime(2026, 11, 2, 14, 25, 0, tzinfo=TZ_VN)
    t_sess2_start = datetime(2026, 11, 2, 14, 40, 0, tzinfo=TZ_VN)
    t_sess2_end = datetime(2026, 11, 2, 15, 5, 0, tzinfo=TZ_VN)
    t_sess3_start = datetime(2026, 11, 2, 18, 0, 0, tzinfo=TZ_VN)
    t_sess3_end = datetime(2026, 11, 2, 18, 25, 0, tzinfo=TZ_VN)
    deadline_dt = task_deadline or datetime(2026, 11, 5, 18, 0, 0, tzinfo=TZ_VN)

    db.add(
        User(
            id=user_id,
            email=f"issue38_{user_id.hex[:8]}@proplan.test",
            hashed_password="mocked_password",
            display_name="Nguyễn Bảo An",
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
            reminder_offsets=[900, 600, 300],
            buffer_multiplier=1.2,
            reminder_style="gentle",
        )
    )

    avail_id = uuid4()
    db.add(
        AvailabilityRow(
            id=avail_id,
            user_id=user_id,
            revision=2,
            timezone="Asia/Ho_Chi_Minh",
            weekly_rules=[
                {
                    "day_of_week": d,
                    "start_local_time": "08:00",
                    "end_local_time": "22:00",
                }
                for d in range(7)
            ],
            date_overrides=[],
            task_limits=[],
            source="manual",
            confirmed_at=t_sess1_start - timedelta(days=1),
        )
    )
    await db.flush()

    db.add(
        CalendarConnection(
            id=uuid4(),
            user_id=user_id,
            revision=1,
            provider="google",
            account_ref="baoan@proplan.test",
            read_calendar_ids=["primary"],
            write_calendar_id="proplan_secondary",
            granted_scopes=["https://www.googleapis.com/auth/calendar"],
            connection_state="connected",
            credential_ref="encrypted_cred",
            last_successful_sync_at=t_sess1_start - timedelta(minutes=10),
        )
    )
    db.add(
        PlanningContext(
            id=uuid4(),
            user_id=user_id,
            revision=1,
            availability_id=avail_id,
            availability_revision=2,
            selected_calendar_ids=["primary"],
            query_start=datetime(2026, 11, 2, 0, 0, 0, tzinfo=TZ_VN),
            query_end=datetime(2026, 11, 9, 0, 0, 0, tzinfo=TZ_VN),
            busy_intervals=[],
            fetched_at=t_sess1_start - timedelta(minutes=10),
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
            title="Hoàn thiện tài liệu tổng kết",
            description="Viết và rà soát tài liệu tổng kết tuần",
            scope="3 mục chính",
            time_constraint={
                "mode": "deadline",
                "at": deadline_dt.isoformat(),
                "timezone": "Asia/Ho_Chi_Minh",
            },
            importance=1,
            status="in_progress",
            decomposition_state="complete",
            unexpanded_scope=None,
        )
    )
    db.add(
        StepRow(
            id=step1_id,
            user_id=user_id,
            task_id=task1_id,
            revision=1,
            order_index=1,
            title="Soạn thảo nội dung mục 1",
            expected_output="Bản nháp mục 1 đạt baseline",
            estimated_base_seconds=1500,
            remaining_base_seconds=1500,
            buffer_multiplier=1.2,
            estimate_source="ai",
            status="in_progress",
        )
    )
    await db.flush()

    db.add(
        SessionRow(
            id=sess1_id,
            user_id=user_id,
            step_id=step1_id,
            revision=1,
            scheduled_start=t_sess1_start,
            scheduled_end=t_sess1_end,
            title="Phiên soạn mục 1",
            session_goal="Viết xong khung ý mục 1",
            expected_output="Xong 3 đoạn ý chính mục 1",
            micro_task_text="Mở file nháp và gõ tiêu đề mục 1",
            micro_task_seconds=None if nullable_micro_seconds else 120,
            work_seconds=1500,
            rest_seconds=0,
            segments=[{"order_index": 0, "kind": "work", "duration_seconds": 1500}],
            duration_seconds=1500,
            schedule_revision=1,
            status="awaiting_checkin",
            start_state="started",
            start_decision_due_at=t_sess1_start + timedelta(minutes=5),
        )
    )

    if not single_session and not with_step2_session:
        db.add(
            SessionRow(
                id=sess2_id,
                user_id=user_id,
                step_id=step1_id,
                revision=1,
                scheduled_start=t_sess2_start,
                scheduled_end=t_sess2_end,
                title="Phiên hoàn thiện mục 1",
                micro_task_text="Mở lại mục 1 để bổ sung ví dụ",
                micro_task_seconds=120,
                work_seconds=1500,
                rest_seconds=0,
                segments=[{"order_index": 0, "kind": "work", "duration_seconds": 1500}],
                duration_seconds=1500,
                schedule_revision=1,
                status="scheduled",
                start_state="waiting",
                start_decision_due_at=t_sess2_start + timedelta(minutes=5),
            )
        )

    if with_evening_session:
        db.add(
            SessionRow(
                id=sess3_id,
                user_id=user_id,
                step_id=step1_id,
                revision=1,
                scheduled_start=t_sess3_start,
                scheduled_end=t_sess3_end,
                title="Phiên rà soát buổi tối",
                micro_task_text="Đọc lướt lại phần vừa soạn",
                micro_task_seconds=120,
                work_seconds=1500,
                rest_seconds=0,
                segments=[{"order_index": 0, "kind": "work", "duration_seconds": 1500}],
                duration_seconds=1500,
                schedule_revision=1,
                status="scheduled",
                start_state="waiting",
                start_decision_due_at=t_sess3_start + timedelta(minutes=5),
            )
        )

    if with_step2_session:
        db.add(
            StepRow(
                id=step2_id,
                user_id=user_id,
                task_id=task1_id,
                revision=1,
                order_index=2,
                title="Kiểm tra lại định dạng mục 2",
                expected_output="Tài liệu sạch lỗi chính tả",
                estimated_base_seconds=1500,
                remaining_base_seconds=1500,
                buffer_multiplier=1.2,
                estimate_source="ai",
                status="pending",
            )
        )
        await db.flush()
        db.add(
            SessionRow(
                id=sess_step2_id,
                user_id=user_id,
                step_id=step2_id,
                revision=1,
                scheduled_start=t_sess2_start,
                scheduled_end=t_sess2_end,
                title="Phiên rà soát bước 2",
                micro_task_text="Mở trang cuối tài liệu",
                micro_task_seconds=120,
                work_seconds=1500,
                rest_seconds=0,
                segments=[{"order_index": 0, "kind": "work", "duration_seconds": 1500}],
                duration_seconds=1500,
                schedule_revision=1,
                status="scheduled",
                start_state="waiting",
                start_decision_due_at=t_sess2_start + timedelta(minutes=5),
            )
        )

    if with_other_task:
        db.add(
            TaskRow(
                id=task2_id,
                user_id=user_id,
                revision=1,
                title="Công việc khác không được đụng chạm",
                description="Đọc sách chuyên ngành",
                scope="1 chương",
                time_constraint={
                    "mode": "deadline",
                    "at": datetime(2026, 11, 5, 21, 0, 0, tzinfo=TZ_VN).isoformat(),
                    "timezone": "Asia/Ho_Chi_Minh",
                },
                importance=1,
                status="scheduled",
                decomposition_state="complete",
                unexpanded_scope=None,
            )
        )
        db.add(
            StepRow(
                id=task2_step_id,
                user_id=user_id,
                task_id=task2_id,
                revision=1,
                order_index=1,
                title="Đọc chương 1",
                expected_output="Ghi chú 3 ý chính",
                estimated_base_seconds=1500,
                remaining_base_seconds=1500,
                buffer_multiplier=1.2,
                estimate_source="ai",
                status="pending",
            )
        )
        await db.flush()
        db.add(
            SessionRow(
                id=sess_other_id,
                user_id=user_id,
                step_id=task2_step_id,
                revision=1,
                scheduled_start=datetime(2026, 11, 2, 20, 0, 0, tzinfo=TZ_VN),
                scheduled_end=datetime(2026, 11, 2, 20, 25, 0, tzinfo=TZ_VN),
                micro_task_text="Mở sách chương 1",
                micro_task_seconds=120,
                work_seconds=1500,
                rest_seconds=0,
                segments=[{"order_index": 0, "kind": "work", "duration_seconds": 1500}],
                duration_seconds=1500,
                schedule_revision=1,
                status="scheduled",
                start_state="waiting",
                start_decision_due_at=datetime(2026, 11, 2, 20, 5, 0, tzinfo=TZ_VN),
            )
        )

    await db.flush()

    db.add(
        SessionRun(
            id=run1_id,
            user_id=user_id,
            session_id=sess1_id,
            device_id="android_test_device",
            revision=1,
            run_state="awaiting_checkin",
            started_at=t_sess1_start,
            ended_at=t_sess1_end,
            work_elapsed_seconds=1500,
            rest_elapsed_seconds=0,
            actual_work_seconds=1500,
            actual_source="timer",
            outcome="unknown",
            checkin_timeout_at=t_sess1_end + timedelta(minutes=5),
            settings_snapshot={
                "work_interval_seconds": 1500,
                "rest_interval_seconds": 300,
                "micro_task_seconds": 120,
            },
        )
    )
    db.add(
        ScheduleVersionRow(
            id=uuid4(),
            user_id=user_id,
            version_number=1,
            base_version=None,
            approved_at=t_sess1_start - timedelta(hours=2),
            affected_task_ids=[str(task1_id)],
            min_inter_session_gap_seconds=900,
            alarm_sync_state="synced",
        )
    )
    await db.commit()

    return {
        "user_id": user_id,
        "task1_id": task1_id,
        "step1_id": step1_id,
        "step2_id": step2_id,
        "sess1_id": sess1_id,
        "sess2_id": sess2_id,
        "sess3_id": sess3_id,
        "sess_step2_id": sess_step2_id,
        "run1_id": run1_id,
        "task2_id": task2_id,
        "sess_other_id": sess_other_id,
        "t_sess1_start": t_sess1_start,
        "t_sess1_end": t_sess1_end,
        "t_sess2_start": t_sess2_start,
        "t_sess3_start": t_sess3_start,
        "t_sess3_end": t_sess3_end,
    }


async def _create_postpone_checkin(
    client: httpx.AsyncClient,
    headers: dict[str, str],
    *,
    run_id: UUID,
    asked_at: datetime,
    key_prefix: str,
) -> str:
    r_ci = await client.post(
        f"/api/v1/runs/{run_id}/check-ins",
        headers={**headers, "Idempotency-Key": f"{key_prefix}-ci"},
        json={
            "kind": "final",
            "asked_at": asked_at.isoformat(),
            "expected_run_revision": 1,
        },
    )
    assert r_ci.status_code == 201, r_ci.text
    ci_id = r_ci.json()["data"]["checkin_id"]

    r_resp = await client.put(
        f"/api/v1/check-ins/{ci_id}/response",
        headers={**headers, "Idempotency-Key": f"{key_prefix}-resp"},
        json={
            "expected_response_revision": 0,
            "responded_at": (asked_at + timedelta(seconds=15)).isoformat(),
            "session_outcome": "skipped",
            "skip_scope": "postpone_session",
            "step_completed": False,
            "task_completed": False,
        },
    )
    assert r_resp.status_code == 200, r_resp.text
    return ci_id


def _proposal_payload(task1_id: UUID) -> dict[str, Any]:
    return {
        "trigger_reason": "checkin_skipped",
        "target_task_id": str(task1_id),
        "allowed_task_ids": [str(task1_id)],
        "expected_base_schedule_revision": 1,
        "expected_source_revisions": {
            "task": 1,
            "schedule": 1,
            "availability": 1,
            "settings": 1,
            "calendar": 1,
        },
    }


@pytest.mark.asyncio
async def test_issue38_single_session_postpone_creates_replacement_and_preserves_other_task(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    async def _override_db():
        async with sf() as session:
            yield session

    app.dependency_overrides[get_db] = _override_db
    t_fixed = datetime(2026, 11, 2, 14, 25, 30, tzinfo=TZ_VN)
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or t_fixed)

    try:
        async with sf() as db:
            ids = await _seed_postpone_env(
                db,
                single_session=True,
                with_other_task=True,
                nullable_micro_seconds=True,
            )

        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(ids["user_id"])
            await _create_postpone_checkin(
                client,
                headers,
                run_id=ids["run1_id"],
                asked_at=ids["t_sess1_end"],
                key_prefix="single",
            )

            r_prop = await client.post(
                "/api/v1/proposals",
                headers={**headers, "Idempotency-Key": "single-prop"},
                json=_proposal_payload(ids["task1_id"]),
            )
            assert r_prop.status_code == 201, r_prop.text
            prop = r_prop.json()["data"]
            assert prop["feasibility"]["status"] == "feasible"
            assert prop["feasibility"]["confirmable"] is True

            adds = prop["proposed_changes"]["sessions_to_add"]
            assert len(adds) == 1
            ad = adds[0]
            assert ad["action"] == "create_session"
            assert ad["reason"] == "postpone_session_replacement"
            assert ad["source_run_id"] == str(ids["run1_id"])
            assert ad["after"]["step_id"] == str(ids["step1_id"])
            assert ad["after"]["title"] == "Phiên soạn mục 1"
            assert ad["after"]["session_goal"] == "Viết xong khung ý mục 1"
            assert ad["after"]["expected_output"] == "Xong 3 đoạn ý chính mục 1"
            assert ad["after"]["micro_task_seconds"] == 0
            assert datetime.fromisoformat(ad["after"]["start"]) >= (
                t_fixed + timedelta(minutes=15)
            ).replace(second=0, microsecond=0)

            r_app = await client.post(
                f"/api/v1/proposals/{prop['proposal_id']}/approve",
                headers={**headers, "Idempotency-Key": "single-app"},
                json={
                    "expected_proposal_revision": 1,
                    "expected_base_schedule_revision": 1,
                    "expected_source_revisions": {
                        "task": 1,
                        "schedule": 1,
                        "availability": 1,
                        "settings": 1,
                        "calendar": 1,
                    },
                    "start_continuation": False,
                },
            )
            assert r_app.status_code == 200, r_app.text

        async with sf() as db:
            step_sessions = (
                await db.scalars(
                    select(SessionRow)
                    .where(SessionRow.step_id == ids["step1_id"])
                    .order_by(SessionRow.scheduled_start.asc())
                )
            ).all()
            assert len(step_sessions) == 2
            orig_sess = next(s for s in step_sessions if s.id == ids["sess1_id"])
            rep_sess = next(s for s in step_sessions if s.id != ids["sess1_id"])
            assert orig_sess.status == "skipped"
            assert rep_sess.status == "scheduled"
            assert rep_sess.schedule_revision == 2
            assert rep_sess.title == "Phiên soạn mục 1"

            rems = (
                await db.scalars(select(Reminder).where(Reminder.session_id == rep_sess.id))
            ).all()
            assert len(rems) >= 1

            jobs = (
                await db.scalars(
                    select(CalendarSyncJob).where(
                        CalendarSyncJob.target_kind == "session_event",
                        CalendarSyncJob.target_ref == str(rep_sess.id),
                        CalendarSyncJob.operation == "create",
                    )
                )
            ).all()
            assert len(jobs) == 1

            other_sess = await db.scalar(
                select(SessionRow).where(SessionRow.id == ids["sess_other_id"])
            )
            assert other_sess is not None
            assert other_sess.scheduled_start.astimezone(TZ_VN) == datetime(
                2026, 11, 2, 20, 0, 0, tzinfo=TZ_VN
            )
            assert other_sess.schedule_revision == 1
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


@pytest.mark.asyncio
async def test_issue38_multi_session_same_step_order_and_no_gratuitous_shift(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    async def _override_db():
        async with sf() as session:
            yield session

    app.dependency_overrides[get_db] = _override_db
    t_fixed = datetime(2026, 11, 2, 14, 25, 30, tzinfo=TZ_VN)
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or t_fixed)

    try:
        async with sf() as db:
            ids = await _seed_postpone_env(db, with_evening_session=True)

        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(ids["user_id"])
            await _create_postpone_checkin(
                client,
                headers,
                run_id=ids["run1_id"],
                asked_at=ids["t_sess1_end"],
                key_prefix="multi",
            )

            r_prop = await client.post(
                "/api/v1/proposals",
                headers={**headers, "Idempotency-Key": "multi-prop"},
                json=_proposal_payload(ids["task1_id"]),
            )
            assert r_prop.status_code == 201, r_prop.text
            changes = r_prop.json()["data"]["proposed_changes"]

            assert len(changes["sessions_to_add"]) == 1
            rep_end = datetime.fromisoformat(changes["sessions_to_add"][0]["after"]["end"])
            rep_start = datetime.fromisoformat(changes["sessions_to_add"][0]["after"]["start"])
            assert rep_start == datetime(2026, 11, 2, 14, 40, 0, tzinfo=TZ_VN)

            moves_by_id = {m["session_id"]: m for m in changes["sessions_to_move"]}
            assert str(ids["sess2_id"]) in moves_by_id
            sess2_new_start = datetime.fromisoformat(moves_by_id[str(ids["sess2_id"])]["to_start"])
            assert sess2_new_start >= rep_end + timedelta(seconds=900)
            # Phiên buổi tối (18:00) không chạm khung bù hay gap -> KHÔNG bị dời oan +30 phút
            assert str(ids["sess3_id"]) not in moves_by_id
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


@pytest.mark.asyncio
@pytest.mark.parametrize("choose_next", [True, False])
async def test_issue38_multi_step_order_preserved_no_start_deadlock(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch, choose_next: bool
) -> None:
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    async def _override_db():
        async with sf() as session:
            yield session

    app.dependency_overrides[get_db] = _override_db
    t_fixed = datetime(2026, 11, 2, 14, 25, 30, tzinfo=TZ_VN)
    run_clock = {"now": datetime(2026, 11, 2, 14, 40, 0, tzinfo=TZ_VN)}
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or t_fixed)
    monkeypatch.setattr(run_service, "_current_utc_now", lambda now=None: now or run_clock["now"])

    try:
        async with sf() as db:
            ids = await _seed_postpone_env(db, with_step2_session=True)

        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(ids["user_id"])
            await _create_postpone_checkin(
                client,
                headers,
                run_id=ids["run1_id"],
                asked_at=ids["t_sess1_end"],
                key_prefix="steporder",
            )

            r_prop = await client.post(
                "/api/v1/proposals",
                headers={**headers, "Idempotency-Key": "steporder-prop"},
                json=_proposal_payload(ids["task1_id"]),
            )
            assert r_prop.status_code == 201, r_prop.text
            prop = r_prop.json()["data"]
            changes = prop["proposed_changes"]

            rep_start = datetime.fromisoformat(changes["sessions_to_add"][0]["after"]["start"])
            rep_end = datetime.fromisoformat(changes["sessions_to_add"][0]["after"]["end"])
            moves_by_id = {m["session_id"]: m for m in changes["sessions_to_move"]}
            assert str(ids["sess_step2_id"]) in moves_by_id
            step2_new_start = datetime.fromisoformat(
                moves_by_id[str(ids["sess_step2_id"])]["to_start"]
            )
            assert rep_end + timedelta(seconds=900) <= step2_new_start
            assert rep_start < step2_new_start

            r_app = await client.post(
                f"/api/v1/proposals/{prop['proposal_id']}/approve",
                headers={**headers, "Idempotency-Key": "steporder-app"},
                json={
                    "expected_proposal_revision": 1,
                    "expected_base_schedule_revision": 1,
                    "expected_source_revisions": {
                        "task": 1,
                        "schedule": 1,
                        "availability": 1,
                        "settings": 1,
                        "calendar": 1,
                    },
                    "start_continuation": False,
                },
            )
            assert r_app.status_code == 200, r_app.text

        async with sf() as db:
            rep_sess = await db.scalar(
                select(SessionRow).where(
                    SessionRow.step_id == ids["step1_id"],
                    SessionRow.status == "scheduled",
                )
            )
            assert rep_sess is not None
            rep_sess_id = rep_sess.id

        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(ids["user_id"])
            # Vẫn xếp phiên theo thứ tự, người dùng có thể tự chọn bước chạy trước.
            if choose_next:
                run_clock["now"] = datetime(2026, 11, 2, 15, 20, 0, tzinfo=TZ_VN)
                r_s2 = await client.post(
                    f"/api/v1/sessions/{ids['sess_step2_id']}/start",
                    headers={**headers, "Idempotency-Key": "start-step2-chosen"},
                    json={
                        "expected_schedule_revision": 2,
                        "device_id": "android_test_device",
                        "requested_start_at": datetime(2026, 11, 2, 15, 20, 0, tzinfo=TZ_VN).isoformat(),
                    },
                )
                assert r_s2.status_code == 201, r_s2.text
                return

            # Phiên bù Step 1 chạy được ngay, không deadlock
            run_clock["now"] = datetime(2026, 11, 2, 14, 40, 0, tzinfo=TZ_VN)
            r_s1 = await client.post(
                f"/api/v1/sessions/{rep_sess_id}/start",
                headers={**headers, "Idempotency-Key": "start-step1-rep"},
                json={
                    "expected_schedule_revision": 2,
                    "device_id": "android_test_device",
                    "requested_start_at": datetime(2026, 11, 2, 14, 40, 0, tzinfo=TZ_VN).isoformat(),
                },
            )
            assert r_s1.status_code == 201, r_s1.text
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


@pytest.mark.asyncio
async def test_issue38_postpone_idempotent_after_approval(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    async def _override_db():
        async with sf() as session:
            yield session

    app.dependency_overrides[get_db] = _override_db
    t_fixed = datetime(2026, 11, 2, 14, 25, 30, tzinfo=TZ_VN)
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or t_fixed)

    try:
        async with sf() as db:
            ids = await _seed_postpone_env(db, single_session=True)

        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(ids["user_id"])
            await _create_postpone_checkin(
                client,
                headers,
                run_id=ids["run1_id"],
                asked_at=ids["t_sess1_end"],
                key_prefix="idem",
            )

            r_p1 = await client.post(
                "/api/v1/proposals",
                headers={**headers, "Idempotency-Key": "idem-p1"},
                json=_proposal_payload(ids["task1_id"]),
            )
            assert r_p1.status_code == 201, r_p1.text
            p1_id = r_p1.json()["data"]["proposal_id"]

            r_app = await client.post(
                f"/api/v1/proposals/{p1_id}/approve",
                headers={**headers, "Idempotency-Key": "idem-app"},
                json={
                    "expected_proposal_revision": 1,
                    "expected_base_schedule_revision": 1,
                    "expected_source_revisions": {
                        "task": 1,
                        "schedule": 1,
                        "availability": 1,
                        "settings": 1,
                        "calendar": 1,
                    },
                    "start_continuation": False,
                },
            )
            assert r_app.status_code == 200, r_app.text

            r_p2 = await client.post(
                "/api/v1/proposals",
                headers={**headers, "Idempotency-Key": "idem-p2"},
                json={
                    "trigger_reason": "checkin_skipped",
                    "target_task_id": str(ids["task1_id"]),
                    "allowed_task_ids": [str(ids["task1_id"])],
                    "expected_base_schedule_revision": 2,
                    "expected_source_revisions": {
                        "task": 1,
                        "schedule": 2,
                        "availability": 1,
                        "settings": 1,
                        "calendar": 1,
                    },
                },
            )
            assert r_p2.status_code == 201, r_p2.text
            assert r_p2.json()["data"]["proposed_changes"]["sessions_to_add"] == []
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


@pytest.mark.asyncio
async def test_issue38_rebuild_shifts_postpone_replacement_after_app_reopen(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    async def _override_db():
        async with sf() as session:
            yield session

    app.dependency_overrides[get_db] = _override_db
    clock = {"now": datetime(2026, 11, 2, 14, 25, 30, tzinfo=TZ_VN)}
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or clock["now"])

    try:
        async with sf() as db:
            ids = await _seed_postpone_env(db, single_session=True)

        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(ids["user_id"])
            await _create_postpone_checkin(
                client,
                headers,
                run_id=ids["run1_id"],
                asked_at=ids["t_sess1_end"],
                key_prefix="reopen",
            )

            r_p1 = await client.post(
                "/api/v1/proposals",
                headers={**headers, "Idempotency-Key": "reopen-p1"},
                json=_proposal_payload(ids["task1_id"]),
            )
            assert r_p1.status_code == 201, r_p1.text
            p1_id = r_p1.json()["data"]["proposal_id"]

            # Giả lập tắt app mở lại lúc 15:10 (đã qua giờ đề xuất 14:40)
            clock["now"] = datetime(2026, 11, 2, 15, 10, 0, tzinfo=TZ_VN)
            r_cur = await client.get("/api/v1/proposals/current", headers=headers)
            assert r_cur.status_code == 200, r_cur.text
            assert r_cur.json()["data"]["stale"] is True

            r_reb = await client.post(
                f"/api/v1/proposals/{p1_id}/rebuild",
                headers={**headers, "Idempotency-Key": "reopen-reb"},
                json={"expected_proposal_revision": 1, "request_text": "Tính lại theo giờ mở app"},
            )
            assert r_reb.status_code == 201, r_reb.text
            p2 = r_reb.json()["data"]
            assert p2["stale"] is False
            adds = p2["proposed_changes"]["sessions_to_add"]
            assert len(adds) == 1
            assert datetime.fromisoformat(adds[0]["after"]["start"]) >= (
                clock["now"] + timedelta(minutes=15)
            ).replace(second=0, microsecond=0)

            r_app = await client.post(
                f"/api/v1/proposals/{p2['proposal_id']}/approve",
                headers={**headers, "Idempotency-Key": "reopen-app"},
                json={
                    "expected_proposal_revision": p2["proposal_revision"],
                    "expected_base_schedule_revision": 1,
                    "expected_source_revisions": {
                        "task": 1,
                        "schedule": 1,
                        "availability": 1,
                        "settings": 1,
                        "calendar": 1,
                    },
                    "start_continuation": False,
                },
            )
            assert r_app.status_code == 200, r_app.text
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


@pytest.mark.asyncio
async def test_issue38_checkin_edit_invalidates_pending_postpone_proposal(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    async def _override_db():
        async with sf() as session:
            yield session

    app.dependency_overrides[get_db] = _override_db
    t_fixed = datetime(2026, 11, 2, 14, 25, 30, tzinfo=TZ_VN)
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or t_fixed)

    try:
        async with sf() as db:
            ids = await _seed_postpone_env(db, single_session=True)

        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(ids["user_id"])
            ci_id = await _create_postpone_checkin(
                client,
                headers,
                run_id=ids["run1_id"],
                asked_at=ids["t_sess1_end"],
                key_prefix="undo",
            )

            r_p1 = await client.post(
                "/api/v1/proposals",
                headers={**headers, "Idempotency-Key": "undo-p1"},
                json=_proposal_payload(ids["task1_id"]),
            )
            assert r_p1.status_code == 201, r_p1.text
            p1_id = r_p1.json()["data"]["proposal_id"]

            # User hoàn tác / sửa check-in từ postpone_session sang skip_session
            r_edit = await client.put(
                f"/api/v1/check-ins/{ci_id}/response",
                headers={**headers, "Idempotency-Key": "undo-edit"},
                json={
                    "expected_response_revision": 1,
                    "responded_at": (ids["t_sess1_end"] + timedelta(seconds=20)).isoformat(),
                    "session_outcome": "skipped",
                    "skip_scope": "skip_session",
                    "step_completed": False,
                    "task_completed": False,
                },
            )
            assert r_edit.status_code == 200, r_edit.text

            r_cur = await client.get("/api/v1/proposals/current", headers=headers)
            assert r_cur.status_code == 200, r_cur.text
            assert r_cur.json()["data"]["stale"] is True

            r_app = await client.post(
                f"/api/v1/proposals/{p1_id}/approve",
                headers={**headers, "Idempotency-Key": "undo-app"},
                json={
                    "expected_proposal_revision": 1,
                    "expected_base_schedule_revision": 1,
                    "expected_source_revisions": {
                        "task": 1,
                        "schedule": 1,
                        "availability": 1,
                        "settings": 1,
                        "calendar": 1,
                    },
                    "start_continuation": False,
                },
            )
            assert r_app.status_code == 409, r_app.text
            assert r_app.json()["error"]["code"] == "SOURCE_CHANGED"

        async with sf() as db:
            scheduled_rep = (
                await db.scalars(
                    select(SessionRow).where(
                        SessionRow.step_id == ids["step1_id"],
                        SessionRow.status == "scheduled",
                    )
                )
            ).all()
            assert scheduled_rep == []
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


@pytest.mark.asyncio
async def test_issue38_tight_deadline_postpone_returns_infeasible_deficit(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    async def _override_db():
        async with sf() as session:
            yield session

    app.dependency_overrides[get_db] = _override_db
    t_fixed = datetime(2026, 11, 2, 14, 25, 30, tzinfo=TZ_VN)
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or t_fixed)

    try:
        async with sf() as db:
            ids = await _seed_postpone_env(
                db,
                single_session=True,
                task_deadline=datetime(2026, 11, 2, 14, 50, 0, tzinfo=TZ_VN),
            )

        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(ids["user_id"])
            await _create_postpone_checkin(
                client,
                headers,
                run_id=ids["run1_id"],
                asked_at=ids["t_sess1_end"],
                key_prefix="deficit",
            )

            r_prop = await client.post(
                "/api/v1/proposals",
                headers={**headers, "Idempotency-Key": "deficit-prop"},
                json=_proposal_payload(ids["task1_id"]),
            )
            assert r_prop.status_code == 201, r_prop.text
            prop = r_prop.json()["data"]
            assert prop["feasibility"]["status"] == "infeasible"
            assert prop["feasibility"]["confirmable"] is False
            assert (prop["feasibility"]["deficit_seconds"] or 0) > 0
            codes = {b["code"] for b in prop["feasibility"]["blocking_reasons"]}
            assert "DEADLINE_EXCEEDED" in codes
            assert prop["proposed_changes"]["sessions_to_add"] == []
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


@pytest.mark.asyncio
async def test_uf6_pull_forward_multitask_sorts_by_time_not_cross_task_step_order(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    """PR #41 P2 (#3): Giữ thứ tự theo giờ giữa nhiều Task khi pull-forward, tránh Step 1 Task sau cướp slot trước hạn của Step 2 Task trước."""
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    async def _override_db():
        async with sf() as session:
            yield session

    app.dependency_overrides[get_db] = _override_db
    # Now = 10:00 -> initial_cursor = 10:15
    now_local = datetime(2026, 11, 2, 10, 0, 0, tzinfo=TZ_VN)
    monkeypatch.setattr(
        reschedule_service,
        "_current_utc_now",
        lambda now=None: now or now_local.astimezone(UTC),
    )

    user_id = uuid4()
    avail_id = uuid4()
    task_a_id = uuid4()
    task_a_s1_id = uuid4()
    task_a_s2_id = uuid4()
    task_b_id = uuid4()
    task_b_s1_id = uuid4()
    sess_a_s2_id = uuid4()
    sess_b_s1_id = uuid4()

    # Khung rảnh duy nhất trước hạn Task A (11:00) là 10:15..10:55 (chỉ đủ 1 phiên 25p vì có gap 900s),
    # cộng thêm khung chiều 14:00..16:00 (hạn Task B là 16:00).
    slot_morning_start = datetime(2026, 11, 2, 10, 15, 0, tzinfo=TZ_VN)
    slot_morning_end = datetime(2026, 11, 2, 10, 55, 0, tzinfo=TZ_VN)
    slot_afternoon_start = datetime(2026, 11, 2, 14, 0, 0, tzinfo=TZ_VN)
    slot_afternoon_end = datetime(2026, 11, 2, 16, 0, 0, tzinfo=TZ_VN)

    # Hiện trạng trước pull-forward: Task A step 2 đang ở 10:30 (sớm hơn), Task B step 1 ở 14:30 (muộn hơn).
    orig_a_s2_start = datetime(2026, 11, 2, 10, 30, 0, tzinfo=TZ_VN)
    orig_a_s2_end = datetime(2026, 11, 2, 10, 55, 0, tzinfo=TZ_VN)
    orig_b_s1_start = datetime(2026, 11, 2, 14, 30, 0, tzinfo=TZ_VN)
    orig_b_s1_end = datetime(2026, 11, 2, 14, 55, 0, tzinfo=TZ_VN)

    try:
        async with sf() as db:
            db.add(User(id=user_id, email="uf6_multitask@proplan.test", display_name="MultiTask"))
            await db.flush()
            db.add(
                UserPreferenceRow(
                    user_id=user_id,
                    revision=1,
                    effective_revision=1,
                    work_interval_seconds=1500,
                    rest_interval_seconds=0,
                    micro_task_seconds=0,
                    reminder_offsets=[900, 600, 300],
                    buffer_multiplier=1.0,
                    reminder_style="gentle",
                )
            )
            db.add(
                AvailabilityRow(
                    id=avail_id,
                    user_id=user_id,
                    revision=1,
                    timezone="Asia/Ho_Chi_Minh",
                    weekly_rules=[],
                    date_overrides=[
                        {
                            "date": "2026-11-02",
                            "intervals": [
                                {"start_local": "10:15", "end_local": "10:55"},
                                {"start_local": "14:00", "end_local": "16:00"},
                            ],
                        }
                    ],
                    task_limits=[],
                    source="manual",
                    confirmed_at=now_local - timedelta(days=1),
                )
            )
            await db.flush()
            db.add(
                PlanningContext(
                    id=uuid4(),
                    user_id=user_id,
                    revision=1,
                    availability_id=avail_id,
                    availability_revision=1,
                    selected_calendar_ids=["primary"],
                    query_start=now_local - timedelta(hours=2),
                    query_end=now_local + timedelta(days=3),
                    busy_intervals=[],
                    fetched_at=now_local - timedelta(minutes=5),
                    sync_state="ok",
                    calendar_errors=[],
                    event_snapshots=[],
                    coverage_state="complete",
                    manual_busy_intervals=[],
                    excluded_sources=[],
                    selected_calendar_sources=[],
                )
            )
            # Task A: hạn 11:00 sáng, Step 1 đã xong, Step 2 (order_index=2) cần chạy sáng
            db.add(
                TaskRow(
                    id=task_a_id,
                    user_id=user_id,
                    revision=1,
                    title="Task A hạn 11h sáng",
                    description="Hoàn tất bước 2 trước 11h",
                    scope="2 bước",
                    time_constraint={
                        "mode": "deadline",
                        "at": datetime(2026, 11, 2, 11, 0, 0, tzinfo=TZ_VN).isoformat(),
                        "timezone": "Asia/Ho_Chi_Minh",
                    },
                    importance=1,
                    status="in_progress",
                    decomposition_state="complete",
                )
            )
            # Task B: hạn 16:00 chiều, Step 1 (order_index=1)
            db.add(
                TaskRow(
                    id=task_b_id,
                    user_id=user_id,
                    revision=1,
                    title="Task B hạn 16h chiều",
                    description="Làm bước 1 buổi chiều",
                    scope="1 bước",
                    time_constraint={
                        "mode": "deadline",
                        "at": slot_afternoon_end.isoformat(),
                        "timezone": "Asia/Ho_Chi_Minh",
                    },
                    importance=2,
                    status="scheduled",
                    decomposition_state="complete",
                )
            )
            await db.flush()
            db.add_all(
                [
                    StepRow(
                        id=task_a_s1_id,
                        user_id=user_id,
                        task_id=task_a_id,
                        revision=1,
                        order_index=1,
                        title="Task A Bước 1",
                        expected_output="Xong",
                        estimated_base_seconds=1500,
                        remaining_base_seconds=0,
                        buffer_multiplier=1.0,
                        estimate_source="ai",
                        status="completed",
                    ),
                    StepRow(
                        id=task_a_s2_id,
                        user_id=user_id,
                        task_id=task_a_id,
                        revision=1,
                        order_index=2,
                        title="Task A Bước 2",
                        expected_output="Xong trước 11h",
                        estimated_base_seconds=1500,
                        remaining_base_seconds=1500,
                        buffer_multiplier=1.0,
                        estimate_source="ai",
                        status="pending",
                    ),
                    StepRow(
                        id=task_b_s1_id,
                        user_id=user_id,
                        task_id=task_b_id,
                        revision=1,
                        order_index=1,
                        title="Task B Bước 1",
                        expected_output="Xong chiều",
                        estimated_base_seconds=1500,
                        remaining_base_seconds=1500,
                        buffer_multiplier=1.0,
                        estimate_source="ai",
                        status="pending",
                    ),
                ]
            )
            await db.flush()
            db.add_all(
                [
                    SessionRow(
                        id=sess_a_s2_id,
                        user_id=user_id,
                        step_id=task_a_s2_id,
                        revision=1,
                        scheduled_start=orig_a_s2_start,
                        scheduled_end=orig_a_s2_end,
                        title="Phiên A2",
                        micro_task_text="Bắt đầu A2",
                        micro_task_seconds=0,
                        work_seconds=1500,
                        rest_seconds=0,
                        segments=[{"order_index": 0, "kind": "work", "duration_seconds": 1500}],
                        duration_seconds=1500,
                        schedule_revision=1,
                        status="scheduled",
                        start_state="pending",
                    ),
                    SessionRow(
                        id=sess_b_s1_id,
                        user_id=user_id,
                        step_id=task_b_s1_id,
                        revision=1,
                        scheduled_start=orig_b_s1_start,
                        scheduled_end=orig_b_s1_end,
                        title="Phiên B1",
                        micro_task_text="Bắt đầu B1",
                        micro_task_seconds=0,
                        work_seconds=1500,
                        rest_seconds=0,
                        segments=[{"order_index": 0, "kind": "work", "duration_seconds": 1500}],
                        duration_seconds=1500,
                        schedule_revision=1,
                        status="scheduled",
                        start_state="pending",
                    ),
                ]
            )
            db.add(
                ScheduleVersionRow(
                    id=uuid4(),
                    user_id=user_id,
                    version_number=1,
                    base_version=None,
                    approved_at=now_local - timedelta(hours=2),
                    affected_task_ids=[str(task_a_id), str(task_b_id)],
                    min_inter_session_gap_seconds=900,
                    alarm_sync_state="synced",
                )
            )
            await db.commit()

        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(user_id)
            r_prop = await client.post(
                "/api/v1/proposals",
                headers={**headers, "Idempotency-Key": "pull-multi-task"},
                json={
                    "trigger_reason": "early_completion_pull_forward",
                    "target_task_id": None,
                    "allowed_task_ids": [str(task_a_id), str(task_b_id)],
                    "expected_base_schedule_revision": 1,
                    "expected_source_revisions": {
                        "task": 1,
                        "schedule": 1,
                        "availability": 1,
                        "settings": 1,
                        "calendar": 1,
                    },
                },
            )
            assert r_prop.status_code == 201, r_prop.text
            prop = r_prop.json()["data"]
            assert prop["feasibility"]["status"] == "feasible"
            assert prop["feasibility"]["confirmable"] is True
            assert prop["feasibility"]["deficit_seconds"] == 0
            moves_by_id = {m["session_id"]: m for m in prop["proposed_changes"]["sessions_to_move"]}
            assert str(sess_a_s2_id) in moves_by_id
            a2_start = datetime.fromisoformat(moves_by_id[str(sess_a_s2_id)]["after"]["start"])
            assert slot_morning_start <= a2_start < slot_morning_end
            assert str(sess_b_s1_id) in moves_by_id
            b1_start = datetime.fromisoformat(moves_by_id[str(sess_b_s1_id)]["after"]["start"])
            assert b1_start >= slot_afternoon_start
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


@pytest.mark.asyncio
async def test_uf6_checkin_skipped_multitask_mixed_postpone_and_email_word_boundary(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    """Kiểm tra đan xen postpone_session + movable nhiều Task giữ STEP_ORDER trong Task và lọc từ biên 'mai' khỏi 'email'."""
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    async def _override_db():
        async with sf() as session:
            yield session

    app.dependency_overrides[get_db] = _override_db
    # 09:00 sáng -> initial_cursor = 09:15; có request_text chứa "email" KHÔNG được nhảy sang ngày mai!
    now_local = datetime(2026, 11, 2, 9, 0, 0, tzinfo=TZ_VN)
    monkeypatch.setattr(
        reschedule_service,
        "_current_utc_now",
        lambda now=None: now or now_local.astimezone(UTC),
    )

    user_id = uuid4()
    avail_id = uuid4()
    task_a_id, task_b_id = uuid4(), uuid4()
    a_step1_id, a_step2_id, b_step1_id = uuid4(), uuid4(), uuid4()
    a_sess1_id, a_sess2_id, b_sess1_id = uuid4(), uuid4(), uuid4()
    a_run1_id = uuid4()

    try:
        async with sf() as db:
            db.add(User(id=user_id, email="uf6_mixed@proplan.test", display_name="Mixed"))
            await db.flush()
            db.add(
                UserPreferenceRow(
                    user_id=user_id,
                    revision=1,
                    effective_revision=1,
                    work_interval_seconds=1500,
                    rest_interval_seconds=0,
                    micro_task_seconds=0,
                    reminder_offsets=[900, 600, 300],
                    buffer_multiplier=1.0,
                    reminder_style="gentle",
                )
            )
            db.add(
                AvailabilityRow(
                    id=avail_id,
                    user_id=user_id,
                    revision=1,
                    timezone="Asia/Ho_Chi_Minh",
                    weekly_rules=[],
                    date_overrides=[
                        {
                            "date": "2026-11-02",
                            "intervals": [
                                {"start_local": "09:15", "end_local": "12:00"},
                                {"start_local": "14:00", "end_local": "18:00"},
                            ],
                        }
                    ],
                    task_limits=[],
                    source="manual",
                    confirmed_at=now_local - timedelta(days=1),
                )
            )
            await db.flush()
            db.add(
                PlanningContext(
                    id=uuid4(),
                    user_id=user_id,
                    revision=1,
                    availability_id=avail_id,
                    availability_revision=1,
                    selected_calendar_ids=["primary"],
                    query_start=now_local - timedelta(hours=2),
                    query_end=now_local + timedelta(days=3),
                    busy_intervals=[],
                    fetched_at=now_local - timedelta(minutes=5),
                    sync_state="ok",
                    calendar_errors=[],
                    event_snapshots=[],
                    coverage_state="complete",
                    manual_busy_intervals=[],
                    excluded_sources=[],
                    selected_calendar_sources=[],
                )
            )
            db.add_all(
                [
                    TaskRow(
                        id=task_a_id,
                        user_id=user_id,
                        revision=1,
                        title="Task A hoãn bước 1",
                        description="Task A",
                        scope="2 bước",
                        time_constraint={
                            "mode": "deadline",
                            "at": datetime(2026, 11, 2, 18, 0, 0, tzinfo=TZ_VN).isoformat(),
                            "timezone": "Asia/Ho_Chi_Minh",
                        },
                        importance=2,
                        status="in_progress",
                        decomposition_state="complete",
                    ),
                    TaskRow(
                        id=task_b_id,
                        user_id=user_id,
                        revision=1,
                        title="Task B gửi email",
                        description="Task B",
                        scope="1 bước",
                        time_constraint={
                            "mode": "deadline",
                            "at": datetime(2026, 11, 2, 17, 0, 0, tzinfo=TZ_VN).isoformat(),
                            "timezone": "Asia/Ho_Chi_Minh",
                        },
                        importance=1,
                        status="scheduled",
                        decomposition_state="complete",
                    ),
                ]
            )
            await db.flush()
            db.add_all(
                [
                    StepRow(
                        id=a_step1_id,
                        user_id=user_id,
                        task_id=task_a_id,
                        revision=1,
                        order_index=1,
                        title="A bước 1",
                        expected_output="Xong A1",
                        estimated_base_seconds=1500,
                        remaining_base_seconds=1500,
                        buffer_multiplier=1.0,
                        estimate_source="ai",
                        status="in_progress",
                    ),
                    StepRow(
                        id=a_step2_id,
                        user_id=user_id,
                        task_id=task_a_id,
                        revision=1,
                        order_index=2,
                        title="A bước 2",
                        expected_output="Xong A2",
                        estimated_base_seconds=1500,
                        remaining_base_seconds=1500,
                        buffer_multiplier=1.0,
                        estimate_source="ai",
                        status="pending",
                    ),
                    StepRow(
                        id=b_step1_id,
                        user_id=user_id,
                        task_id=task_b_id,
                        revision=1,
                        order_index=1,
                        title="B bước 1",
                        expected_output="Xong B1",
                        estimated_base_seconds=1500,
                        remaining_base_seconds=1500,
                        buffer_multiplier=1.0,
                        estimate_source="ai",
                        status="pending",
                    ),
                ]
            )
            await db.flush()
            db.add_all(
                [
                    SessionRow(
                        id=a_sess1_id,
                        user_id=user_id,
                        step_id=a_step1_id,
                        revision=1,
                        scheduled_start=datetime(2026, 11, 2, 8, 30, 0, tzinfo=TZ_VN),
                        scheduled_end=datetime(2026, 11, 2, 8, 55, 0, tzinfo=TZ_VN),
                        title="Phiên A1",
                        micro_task_text="A1",
                        micro_task_seconds=0,
                        work_seconds=1500,
                        rest_seconds=0,
                        segments=[{"order_index": 0, "kind": "work", "duration_seconds": 1500}],
                        duration_seconds=1500,
                        schedule_revision=1,
                        status="awaiting_checkin",
                        start_state="started",
                    ),
                    SessionRow(
                        id=a_sess2_id,
                        user_id=user_id,
                        step_id=a_step2_id,
                        revision=1,
                        scheduled_start=datetime(2026, 11, 2, 11, 0, 0, tzinfo=TZ_VN),
                        scheduled_end=datetime(2026, 11, 2, 11, 25, 0, tzinfo=TZ_VN),
                        title="Phiên A2",
                        micro_task_text="A2",
                        micro_task_seconds=0,
                        work_seconds=1500,
                        rest_seconds=0,
                        segments=[{"order_index": 0, "kind": "work", "duration_seconds": 1500}],
                        duration_seconds=1500,
                        schedule_revision=1,
                        status="scheduled",
                        start_state="waiting",
                    ),
                    SessionRow(
                        id=b_sess1_id,
                        user_id=user_id,
                        step_id=b_step1_id,
                        revision=1,
                        scheduled_start=datetime(2026, 11, 2, 10, 0, 0, tzinfo=TZ_VN),
                        scheduled_end=datetime(2026, 11, 2, 10, 25, 0, tzinfo=TZ_VN),
                        title="Phiên B1",
                        micro_task_text="B1",
                        micro_task_seconds=0,
                        work_seconds=1500,
                        rest_seconds=0,
                        segments=[{"order_index": 0, "kind": "work", "duration_seconds": 1500}],
                        duration_seconds=1500,
                        schedule_revision=1,
                        status="scheduled",
                        start_state="waiting",
                    ),
                ]
            )
            await db.flush()
            db.add(
                SessionRun(
                    id=a_run1_id,
                    user_id=user_id,
                    session_id=a_sess1_id,
                    device_id="mixed_dev",
                    revision=1,
                    run_state="awaiting_checkin",
                    started_at=datetime(2026, 11, 2, 8, 30, 0, tzinfo=TZ_VN),
                    ended_at=datetime(2026, 11, 2, 8, 55, 0, tzinfo=TZ_VN),
                    work_elapsed_seconds=1500,
                    rest_elapsed_seconds=0,
                    actual_work_seconds=1500,
                    actual_source="timer",
                    outcome="unknown",
                    checkin_timeout_at=datetime(2026, 11, 2, 9, 0, 0, tzinfo=TZ_VN),
                    settings_snapshot={},
                )
            )
            db.add(
                ScheduleVersionRow(
                    id=uuid4(),
                    user_id=user_id,
                    version_number=1,
                    base_version=None,
                    approved_at=now_local - timedelta(hours=2),
                    affected_task_ids=[str(task_a_id), str(task_b_id)],
                    min_inter_session_gap_seconds=900,
                    alarm_sync_state="synced",
                )
            )
            await db.commit()

        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(user_id)
            await _create_postpone_checkin(
                client,
                headers,
                run_id=a_run1_id,
                asked_at=datetime(2026, 11, 2, 8, 55, 0, tzinfo=TZ_VN),
                key_prefix="mixed-postpone",
            )
            r_prop = await client.post(
                "/api/v1/proposals",
                headers={**headers, "Idempotency-Key": "mixed-postpone-prop"},
                json={
                    "trigger_reason": "checkin_skipped",
                    "target_task_id": None,
                    "allowed_task_ids": [str(task_a_id), str(task_b_id)],
                    "request_text": "Hoãn bước A1 để gửi email trước rồi làm nốt trong hôm nay",
                    "expected_base_schedule_revision": 1,
                    "expected_source_revisions": {
                        "task": 1,
                        "schedule": 1,
                        "availability": 1,
                        "settings": 1,
                        "calendar": 1,
                    },
                },
            )
            assert r_prop.status_code == 201, r_prop.text
            prop = r_prop.json()["data"]
            assert prop["feasibility"]["status"] == "feasible"
            adds = prop["proposed_changes"]["sessions_to_add"]
            assert len(adds) == 1
            a1_rep_end = datetime.fromisoformat(adds[0]["after"]["end"])
            # Chắc chắn không bị từ "email" đẩy sang ngày mai (2026-11-03), và STEP_ORDER: A1 bù <= A2
            assert a1_rep_end.astimezone(TZ_VN).date() == date(2026, 11, 2)
            moves_by_id = {m["session_id"]: m for m in prop["proposed_changes"]["sessions_to_move"]}
            a2_start = (
                datetime.fromisoformat(moves_by_id[str(a_sess2_id)]["after"]["start"])
                if str(a_sess2_id) in moves_by_id
                else datetime(2026, 11, 2, 11, 0, 0, tzinfo=TZ_VN)
            )
            assert a1_rep_end + timedelta(seconds=900) <= a2_start
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()
