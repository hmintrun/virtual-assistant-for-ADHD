"""Kiểm thử Advisory Lock đa worker (PG/SQLite) & Maintenance Worker nền (A20 + Stale Proposal)."""

from __future__ import annotations

from datetime import UTC, datetime, timedelta
from unittest.mock import MagicMock
from uuid import uuid4

import pytest
from sqlalchemy import func, select

from app.core.advisory_lock import ADVISORY_LOCK_MAINTENANCE, advisory_lock
from app.core.database import make_engine, session_factory
from app.core.metrics import collect_prometheus_metrics
from app.models import (
    AdaptationSuggestion,
    AuditEvent,
    Base,
    RescheduleProposal,
    Session,
    SessionRun,
    Step,
    Task,
    User,
    UserPreference,
)
from app.services.maintenance_worker import (
    get_maintenance_worker_snapshot,
    reset_maintenance_worker_snapshot,
    run_a20_buffer_adaptation_sweep,
    run_maintenance_cycle,
    run_stale_proposal_sweep,
)


@pytest.fixture(autouse=True)
def _clean_maintenance_state():
    reset_maintenance_worker_snapshot()
    try:
        yield
    finally:
        reset_maintenance_worker_snapshot()


@pytest.mark.asyncio
async def test_advisory_lock_sqlite_mutual_exclusion_and_release(tmp_path):
    engine = make_engine(
        f"sqlite+aiosqlite:///{(tmp_path / 'adv_lock.sqlite3').as_posix()}"
    )
    try:
        async with advisory_lock(engine, ADVISORY_LOCK_MAINTENANCE) as first:
            assert first is True
            # Lần thử thứ 2 trong khi đang giữ khóa phải trả về False ngay (non-blocking)
            async with advisory_lock(engine, ADVISORY_LOCK_MAINTENANCE) as second:
                assert second is False

        # Sau khi nhả khóa phải xin lại được ngay cả khi vòng trước vừa văng lỗi
        with pytest.raises(RuntimeError):
            async with advisory_lock(engine, ADVISORY_LOCK_MAINTENANCE) as acquired:
                assert acquired is True
                raise RuntimeError("boom")

        async with advisory_lock(engine, ADVISORY_LOCK_MAINTENANCE) as third:
            assert third is True
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_advisory_lock_postgresql_autocommit_and_invalidate_on_unlock_failure():
    executed_sql: list[tuple[str, str]] = []
    unlock_should_fail = [False]

    class FakeScalarResult:
        def __init__(self, val: bool) -> None:
            self._val = val

        def scalar(self) -> bool:
            return self._val

    class FakeAsyncConn:
        def __init__(self) -> None:
            self.invalidated = False
            self.isolation = "READ COMMITTED"

        async def execution_options(self, *, isolation_level: str) -> FakeAsyncConn:
            self.isolation = isolation_level
            return self

        async def execute(self, stmt, params=None):
            sql = str(stmt)
            executed_sql.append((sql, self.isolation))
            if "pg_advisory_unlock" in sql and unlock_should_fail[0]:
                raise RuntimeError("connection dropped before unlock")
            return FakeScalarResult(True)

        async def invalidate(self) -> None:
            self.invalidated = True

    last_conn: list[FakeAsyncConn] = []

    class FakeConnectCtx:
        async def __aenter__(self) -> FakeAsyncConn:
            c = FakeAsyncConn()
            last_conn.append(c)
            return c

        async def __aexit__(self, exc_type, exc, tb) -> bool:
            return False

    fake_engine = MagicMock()
    fake_engine.dialect.name = "postgresql"
    fake_engine.connect.side_effect = lambda: FakeConnectCtx()

    # 1. Happy path: AUTOCOMMIT + pg_try_advisory_lock + pg_advisory_unlock, không invalidate
    async with advisory_lock(fake_engine, ADVISORY_LOCK_MAINTENANCE) as acq:
        assert acq is True
    assert executed_sql[0][1] == "AUTOCOMMIT"
    assert "pg_try_advisory_lock" in executed_sql[0][0]
    assert "pg_advisory_unlock" in executed_sql[1][0]
    assert last_conn[0].invalidated is False

    # 2. Unlock lỗi -> bắt buộc gọi conn.invalidate() để không trả connection vẫn giữ lock về pool
    unlock_should_fail[0] = True
    with pytest.raises(RuntimeError):
        async with advisory_lock(fake_engine, ADVISORY_LOCK_MAINTENANCE) as acq2:
            assert acq2 is True
    assert last_conn[1].invalidated is True


@pytest.mark.asyncio
async def test_maintenance_a20_sweep_rotation_cooldown_and_isolated_sessions(tmp_path):
    engine = make_engine(
        f"sqlite+aiosqlite:///{(tmp_path / 'maint_a20.sqlite3').as_posix()}"
    )
    sf = session_factory(engine)
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)

    now = datetime(2026, 12, 7, 9, 0, 0, tzinfo=UTC)
    u1, u2, u3_cool, u4_stable = uuid4(), uuid4(), uuid4(), uuid4()

    async def _seed_user_steps(
        db,
        uid,
        *,
        email: str,
        step_count: int,
        actual_sec: int,
        cooldown_until: datetime | None = None,
    ) -> None:
        db.add(User(id=uid, email=email, display_name=email, is_active=True))
        await db.flush()
        db.add(
            UserPreference(
                user_id=uid,
                work_interval_seconds=1500,
                rest_interval_seconds=300,
                micro_task_seconds=120,
                reminder_offsets=[900, 600, 300],
                effective_revision=1,
                buffer_multiplier=1.2,
                reminder_style="gentle",
                suggestion_cooldown_until=cooldown_until,
            )
        )
        tid = uuid4()
        db.add(
            Task(
                id=tid,
                user_id=uid,
                title=f"Task {email}",
                time_constraint={"kind": "deadline", "deadline_at": now.isoformat()},
                status="in_progress",
                revision=1,
            )
        )
        await db.flush()
        for idx in range(step_count):
            sid = uuid4()
            sess_id = uuid4()
            run_id = uuid4()
            end_ts = now - timedelta(hours=step_count - idx)
            db.add(
                Step(
                    id=sid,
                    user_id=uid,
                    task_id=tid,
                    title=f"Step {idx}",
                    order_index=idx,
                    estimated_base_seconds=1000,
                    remaining_base_seconds=0,
                    buffer_multiplier=1.2,
                    estimate_source="ai_suggested",
                    status="completed",
                )
            )
            await db.flush()
            db.add(
                Session(
                    id=sess_id,
                    user_id=uid,
                    step_id=sid,
                    scheduled_start=end_ts - timedelta(minutes=25),
                    scheduled_end=end_ts,
                    work_seconds=1200,
                    rest_seconds=300,
                    segments=[{"kind": "work", "duration_seconds": 1200}],
                    duration_seconds=1500,
                    schedule_revision=1,
                    status="completed",
                )
            )
            await db.flush()
            db.add(
                SessionRun(
                    id=run_id,
                    user_id=uid,
                    session_id=sess_id,
                    device_id="maint-test-device",
                    started_at=end_ts - timedelta(minutes=25),
                    ended_at=end_ts,
                    run_state="closed",
                    outcome="completed",
                    actual_work_seconds=1000 if idx < step_count // 2 + 1 else actual_sec,
                    actual_source="timer_proxy",
                    settings_snapshot={},
                )
            )

    try:
        async with sf() as db:
            # u4_stable có diff <= 0.2 -> không tạo suggestion (dùng để kiểm cursor quay vòng khi limit=1)
            await _seed_user_steps(db, u1, email="u1@example.com", step_count=8, actual_sec=1600)
            await _seed_user_steps(db, u2, email="u2@example.com", step_count=8, actual_sec=1700)
            await _seed_user_steps(
                db,
                u3_cool,
                email="u3@example.com",
                step_count=8,
                actual_sec=1700,
                cooldown_until=now + timedelta(days=3),
            )
            await _seed_user_steps(db, u4_stable, email="u4@example.com", step_count=8, actual_sec=1200)
            await db.commit()

        # Quét từng batch limit=1 -> qua nhiều lượt phải quét được cả u1 lẫn u2 mà không bị đói
        for _ in range(4):
            await run_a20_buffer_adaptation_sweep(sf, now=now, limit=1)

        async with sf() as db:
            suggs = list((await db.scalars(select(AdaptationSuggestion))).all())
            sugg_users = {s.user_id for s in suggs}
            assert u1 in sugg_users
            assert u2 in sugg_users
            assert u3_cool not in sugg_users
            assert u4_stable not in sugg_users
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_maintenance_stale_proposal_sweep_idempotent_read_only_and_metrics(tmp_path):
    engine = make_engine(
        f"sqlite+aiosqlite:///{(tmp_path / 'maint_stale.sqlite3').as_posix()}"
    )
    sf = session_factory(engine)
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)

    now = datetime(2026, 12, 7, 10, 0, 0, tzinfo=UTC)
    uid = uuid4()
    uid_malformed = uuid4()
    past_slot = now - timedelta(hours=1)
    future_slot = now + timedelta(hours=2)
    step_uuid = uuid4()
    task_uuid = uuid4()

    try:
        stale_id = uuid4()
        malformed_id = uuid4()
        async with sf() as db:
            db.add(User(id=uid, email="stale@example.com", display_name="Stale", is_active=True))
            db.add(
                User(
                    id=uid_malformed,
                    email="malformed@example.com",
                    display_name="Malformed",
                    is_active=True,
                )
            )
            await db.flush()
            db.add(
                UserPreference(
                    user_id=uid,
                    work_interval_seconds=1500,
                    rest_interval_seconds=300,
                    micro_task_seconds=120,
                    reminder_offsets=[900, 600, 300],
                    effective_revision=1,
                    buffer_multiplier=1.2,
                    reminder_style="gentle",
                )
            )
            # Đề xuất có khung giờ đề xuất trong quá khứ -> stale
            db.add(
                RescheduleProposal(
                    id=stale_id,
                    user_id=uid,
                    trigger_reason="user_reschedule",
                    target_task_id=None,
                    allowed_task_ids=[],
                    affected_task_ids=[],
                    base_schedule_revision=0,
                    source_revisions={"task": 0, "schedule": 0, "availability": 0, "settings": 1, "calendar": 0},
                    proposal_revision=1,
                    status="pending",
                    proposed_changes={
                        "sessions_to_move": [],
                        "sessions_to_add": [
                            {
                                "temp_session_id": "s1",
                                "task_id": str(task_uuid),
                                "step_id": str(step_uuid),
                                "reason": "Tạo phiên mới cho phần còn lại",
                                "after": {
                                    "step_id": str(step_uuid),
                                    "start": past_slot.isoformat(),
                                    "end": (past_slot + timedelta(minutes=25)).isoformat(),
                                    "work_seconds": 1200,
                                    "rest_seconds": 300,
                                    "duration_seconds": 1500,
                                },
                            }
                        ],
                        "sessions_to_cancel": [],
                        "steps_to_add": [],
                        "_meta": {},
                    },
                    feasibility={"status": "feasible", "confirmable": True},
                    explanation="Ok",
                )
            )
            # Đề xuất pending có source_revisions bị hỏng (legacy {}) -> evaluate lỗi bị bỏ qua an toàn
            db.add(
                RescheduleProposal(
                    id=malformed_id,
                    user_id=uid_malformed,
                    trigger_reason="user_reschedule",
                    target_task_id=None,
                    allowed_task_ids=[],
                    affected_task_ids=[],
                    base_schedule_revision=0,
                    source_revisions={},
                    proposal_revision=1,
                    status="pending",
                    proposed_changes={
                        "sessions_to_move": [],
                        "sessions_to_add": [
                            {
                                "temp_session_id": "s2",
                                "task_id": str(task_uuid),
                                "step_id": str(step_uuid),
                                "reason": "Tạo phiên mới",
                                "after": {
                                    "step_id": str(step_uuid),
                                    "start": future_slot.isoformat(),
                                    "end": (future_slot + timedelta(minutes=25)).isoformat(),
                                    "work_seconds": 1200,
                                    "rest_seconds": 300,
                                    "duration_seconds": 1500,
                                },
                            }
                        ],
                        "sessions_to_cancel": [],
                        "steps_to_add": [],
                        "_meta": {},
                    },
                    feasibility={"status": "feasible", "confirmable": True},
                    explanation="Ok",
                )
            )
            await db.commit()

        # Lần chạy 1: ghi 1 AuditEvent mới, giữ nguyên status="pending" (UF6 Guardrail)
        cycle1 = await run_maintenance_cycle(sf, engine, now=now)
        assert cycle1.skipped_lock_busy is False
        assert cycle1.stale_proposals is not None
        assert cycle1.stale_proposals.proposals_scanned == 2
        assert cycle1.stale_proposals.stale_count == 1
        assert cycle1.stale_proposals.audit_events_recorded == 1
        assert cycle1.stale_proposals.evaluation_errors == 1

        # Lần chạy 2: idempotent -> 0 AuditEvent trùng
        cycle2 = await run_maintenance_cycle(sf, engine, now=now)
        assert cycle2.stale_proposals is not None
        assert cycle2.stale_proposals.stale_count == 1
        assert cycle2.stale_proposals.audit_events_recorded == 0

        async with sf() as db:
            prop_row = await db.get(RescheduleProposal, stale_id)
            assert prop_row is not None
            assert prop_row.status == "pending"
            assert prop_row.proposal_revision == 1
            ev_count = await db.scalar(
                select(func.count(AuditEvent.id)).where(
                    AuditEvent.event_type == "proposal_stale_detected"
                )
            )
            assert ev_count == 1

        snap = get_maintenance_worker_snapshot()
        assert snap["stale_pending_proposals"] == 1
        assert snap["cycles_completed_total"] == 2

        # Export metrics với db=None vẫn chạy sạch và phản ánh gauge mới nhất
        prom_text = await collect_prometheus_metrics(db=None)
        assert "proplan_maintenance_stale_proposals 1" in prom_text
        assert "proplan_maintenance_cycles_total 2" in prom_text

        # Khi proposal chuyển sang rejected -> lần quét sau gauge tự reset về 0
        async with sf() as db:
            prop_row = await db.get(RescheduleProposal, stale_id)
            assert prop_row is not None
            prop_row.status = "rejected"
            await db.commit()
        async with sf() as db:
            stats3 = await run_stale_proposal_sweep(db, now=now)
            assert stats3.stale_count == 0
        assert get_maintenance_worker_snapshot()["stale_pending_proposals"] == 0
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_maintenance_stale_proposal_sweep_rotates_cursor_without_starvation(tmp_path):
    """PR #41 P2 (#5): Quét theo cursor (updated_at, id) luân phiên qua hết các proposal vượt quá limit."""
    engine = make_engine(
        f"sqlite+aiosqlite:///{(tmp_path / 'maint_stale_cursor.sqlite3').as_posix()}"
    )
    sf = session_factory(engine)
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)

    now = datetime(2026, 12, 7, 10, 0, 0, tzinfo=UTC)
    past_slot = now - timedelta(hours=1)
    future_slot = now + timedelta(hours=2)
    t1 = now - timedelta(minutes=30)
    t2 = now - timedelta(minutes=20)
    # Sắp xếp p2_raw_a < p2_raw_b cùng updated_at t2 (t1 < t2) để kiểm tra tie-break theo id
    p1_id = uuid4()
    u1_id = uuid4()
    p2_raw_a, p2_raw_b = sorted([uuid4(), uuid4()])
    u2_id, u3_id = uuid4(), uuid4()
    step_uuid = uuid4()
    task_uuid = uuid4()

    def _make_prop(pid, uid, slot_dt, upd_at, *, empty_adds: bool = False) -> RescheduleProposal:
        adds = (
            []
            if empty_adds
            else [
                {
                    "temp_session_id": "s1",
                    "task_id": str(task_uuid),
                    "step_id": str(step_uuid),
                    "reason": "Tạo phiên mới",
                    "after": {
                        "step_id": str(step_uuid),
                        "start": slot_dt.isoformat(),
                        "end": (slot_dt + timedelta(minutes=25)).isoformat(),
                        "work_seconds": 1200,
                        "rest_seconds": 300,
                        "duration_seconds": 1500,
                    },
                }
            ]
        )
        return RescheduleProposal(
            id=pid,
            user_id=uid,
            trigger_reason="user_reschedule",
            target_task_id=None,
            allowed_task_ids=[],
            affected_task_ids=[],
            base_schedule_revision=0,
            source_revisions={"task": 0, "schedule": 0, "availability": 0, "settings": 1, "calendar": 0},
            proposal_revision=1,
            status="pending",
            updated_at=upd_at,
            created_at=upd_at,
            proposed_changes={
                "sessions_to_move": [],
                "sessions_to_add": adds,
                "sessions_to_cancel": [],
                "steps_to_add": [],
                "_meta": {},
            },
            feasibility={"status": "feasible", "confirmable": True},
            explanation="Ok",
        )

    try:
        async with sf() as db:
            for uid, em in ((u1_id, "c1@test.local"), (u2_id, "c2@test.local"), (u3_id, "c3@test.local")):
                db.add(User(id=uid, email=em, display_name=em, is_active=True))
                await db.flush()
                db.add(
                    UserPreference(
                        user_id=uid,
                        work_interval_seconds=1500,
                        rest_interval_seconds=300,
                        micro_task_seconds=120,
                        reminder_offsets=[900, 600, 300],
                        effective_revision=1,
                        buffer_multiplier=1.2,
                        reminder_style="gentle",
                    )
                )
            # p1 (cũ nhất, chưa stale) -> p2_raw_a (t2, chưa stale) -> p2_raw_b (t2, STALE!)
            db.add(_make_prop(p1_id, u1_id, future_slot, t1, empty_adds=True))
            db.add(_make_prop(p2_raw_a, u2_id, future_slot, t2, empty_adds=True))
            db.add(_make_prop(p2_raw_b, u3_id, past_slot, t2, empty_adds=False))
            await db.commit()

        # Với limit=1: lượt 1 quét p1 (0 audit), lượt 2 quét p2_raw_a (0 audit), lượt 3 phải tới được p2_raw_b (ghi 1 audit)!
        async with sf() as db:
            st1 = await run_stale_proposal_sweep(db, now=now, limit=1)
            assert st1.proposals_scanned == 1
            assert st1.audit_events_recorded == 0

            st2 = await run_stale_proposal_sweep(db, now=now, limit=1)
            assert st2.proposals_scanned == 1
            assert st2.audit_events_recorded == 0

            st3 = await run_stale_proposal_sweep(db, now=now, limit=1)
            assert st3.proposals_scanned == 1
            assert st3.stale_count == 1
            assert st3.audit_events_recorded == 1

            # Lượt 4 quay vòng về p1, kiểm tra không bỏ sót và giữ nguyên gauge stale_pending_proposals == 1
            st4 = await run_stale_proposal_sweep(db, now=now, limit=1)
            assert st4.proposals_scanned == 1
            assert st4.stale_count == 0
            assert st4.audit_events_recorded == 0
            assert get_maintenance_worker_snapshot()["stale_pending_proposals"] == 1

            # Quét tới p2_raw_b lượt thứ 2 -> vẫn phát hiện stale nhưng không tạo AuditEvent trùng
            await run_stale_proposal_sweep(db, now=now, limit=1)
            st6 = await run_stale_proposal_sweep(db, now=now, limit=1)
            assert st6.stale_count == 1
            assert st6.audit_events_recorded == 0
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_maintenance_stale_proposal_sweep_wrap_around_batch_and_reset_cursor(tmp_path):
    """Kiểm tra wrap_batch (limit=2 trên 3 bản ghi), reset cursor giữa chu kỳ và moved-session stale (#6.1)."""
    engine = make_engine(
        f"sqlite+aiosqlite:///{(tmp_path / 'maint_wrap_reset.sqlite3').as_posix()}"
    )
    sf = session_factory(engine)
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)

    now = datetime(2026, 12, 7, 11, 0, 0, tzinfo=UTC)
    future_slot = now + timedelta(hours=2)
    t1 = now - timedelta(minutes=30)
    t2 = now - timedelta(minutes=20)
    t3 = now - timedelta(minutes=10)
    u1, u2, u3 = uuid4(), uuid4(), uuid4()
    p1_id, p2_id, p3_id = uuid4(), uuid4(), uuid4()
    task_id, step_id, moved_sess_id = uuid4(), uuid4(), uuid4()

    try:
        async with sf() as db:
            for uid, em in ((u1, "w1@test.local"), (u2, "w2@test.local"), (u3, "w3@test.local")):
                db.add(User(id=uid, email=em, display_name=em, is_active=True))
                await db.flush()
                db.add(
                    UserPreference(
                        user_id=uid,
                        work_interval_seconds=1500,
                        rest_interval_seconds=300,
                        micro_task_seconds=120,
                        reminder_offsets=[900, 600, 300],
                        effective_revision=1,
                        buffer_multiplier=1.2,
                        reminder_style="gentle",
                    )
                )
            db.add(
                Task(
                    id=task_id,
                    user_id=u3,
                    title="Moved Task",
                    time_constraint={"kind": "deadline", "deadline_at": (now + timedelta(days=1)).isoformat()},
                    status="in_progress",
                    revision=1,
                )
            )
            await db.flush()
            db.add(
                Step(
                    id=step_id,
                    user_id=u3,
                    task_id=task_id,
                    title="Step 1",
                    order_index=1,
                    estimated_base_seconds=1500,
                    remaining_base_seconds=1500,
                    buffer_multiplier=1.2,
                    estimate_source="ai",
                    status="in_progress",
                )
            )
            await db.flush()
            # Session bị cancelled trong khi proposal moves vẫn giữ scheduled -> phải tính stale (#6.1)
            db.add(
                Session(
                    id=moved_sess_id,
                    user_id=u3,
                    step_id=step_id,
                    scheduled_start=future_slot,
                    scheduled_end=future_slot + timedelta(minutes=25),
                    work_seconds=1500,
                    rest_seconds=0,
                    segments=[{"order_index": 0, "kind": "work", "duration_seconds": 1500}],
                    duration_seconds=1500,
                    schedule_revision=1,
                    status="cancelled",
                )
            )
            await db.flush()
            for pid, uid, upd, moves in (
                (p1_id, u1, t1, []),
                (p2_id, u2, t2, []),
                (
                    p3_id,
                    u3,
                    t3,
                    [
                        {
                            "session_id": str(moved_sess_id),
                            "task_id": str(task_id),
                            "step_id": str(step_id),
                            "before": {"start": future_slot.isoformat(), "end": (future_slot + timedelta(minutes=25)).isoformat()},
                            "after": {"start": future_slot.isoformat(), "end": (future_slot + timedelta(minutes=25)).isoformat()},
                            "shift_seconds": 0,
                            "reason": "user_reschedule",
                        }
                    ],
                ),
            ):
                db.add(
                    RescheduleProposal(
                        id=pid,
                        user_id=uid,
                        trigger_reason="user_reschedule",
                        target_task_id=None,
                        allowed_task_ids=[],
                        affected_task_ids=[],
                        base_schedule_revision=1,
                        source_revisions={"task": 1, "schedule": 1, "availability": 0, "settings": 1, "calendar": 0},
                        proposal_revision=1,
                        status="pending",
                        updated_at=upd,
                        created_at=upd,
                        proposed_changes={
                            "sessions_to_move": moves,
                            "sessions_to_add": [],
                            "sessions_to_cancel": [],
                            "steps_to_add": [],
                            "_meta": {},
                        },
                        feasibility={"status": "feasible", "confirmable": True},
                        explanation="Ok",
                    )
                )
            await db.commit()

        async with sf() as db:
            # Batch 1 (limit=2): quét [p1, p2] -> 0 stale
            b1 = await run_stale_proposal_sweep(db, now=now, limit=2)
            assert b1.proposals_scanned == 2
            assert b1.stale_count == 0
            # Batch 2 (limit=2): quét [p3 (first_batch), p1 (wrap_batch)] trong cùng 1 lượt -> bắt được p3 stale!
            b2 = await run_stale_proposal_sweep(db, now=now, limit=2)
            assert b2.proposals_scanned == 2
            assert b2.stale_count == 1
            assert b2.audit_events_recorded == 1

            # Reset cursor giữa chu kỳ -> lần tiếp theo phải bắt đầu lại từ [p1, p2] (0 stale trong batch)
            reset_maintenance_worker_snapshot()
            b3 = await run_stale_proposal_sweep(db, now=now, limit=2)
            assert b3.proposals_scanned == 2
            assert b3.stale_count == 0
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_maintenance_stale_sweep_catches_expand_next_horizon_and_clears_approved_from_gauge(
    tmp_path,
):
    """Kiểm tra Wave 2: proposal có cả steps_to_add + sessions_to_add (expand_next_horizon) và giảm gauge khi đổi status."""
    engine = make_engine(
        f"sqlite+aiosqlite:///{(tmp_path / 'maint_expand_horizon.sqlite3').as_posix()}"
    )
    sf = session_factory(engine)
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)

    now = datetime(2026, 12, 7, 12, 0, 0, tzinfo=UTC)
    future_slot = now + timedelta(hours=3)
    uid = uuid4()
    task_id = uuid4()
    prop_id = uuid4()
    new_step_id = str(uuid4())

    try:
        reset_maintenance_worker_snapshot()
        async with sf() as db:
            db.add(User(id=uid, email="exp_horizon@test.local", display_name="ExpH", is_active=True))
            await db.flush()
            db.add(
                UserPreference(
                    user_id=uid,
                    work_interval_seconds=1500,
                    rest_interval_seconds=300,
                    micro_task_seconds=120,
                    reminder_offsets=[900, 600, 300],
                    effective_revision=1,
                    buffer_multiplier=1.2,
                    reminder_style="gentle",
                )
            )
            db.add(
                Task(
                    id=task_id,
                    user_id=uid,
                    title="Expand Task Cancelled",
                    time_constraint={"kind": "deadline", "deadline_at": (now + timedelta(days=5)).isoformat()},
                    status="cancelled",
                    revision=1,
                )
            )
            await db.flush()
            db.add(
                RescheduleProposal(
                    id=prop_id,
                    user_id=uid,
                    trigger_reason="expand_next_horizon",
                    target_task_id=None,
                    allowed_task_ids=[],
                    affected_task_ids=[],
                    base_schedule_revision=0,
                    source_revisions={"task": 1, "schedule": 0, "availability": 0, "settings": 1, "calendar": 0},
                    proposal_revision=1,
                    status="pending",
                    updated_at=now - timedelta(minutes=10),
                    created_at=now - timedelta(minutes=10),
                    proposed_changes={
                        "sessions_to_move": [],
                        "sessions_to_add": [
                            {
                                "temp_session_id": "exp-s1",
                                "task_id": str(task_id),
                                "step_id": new_step_id,
                                "reason": "expand_next_horizon",
                                "after": {
                                    "step_id": new_step_id,
                                    "start": future_slot.isoformat(),
                                    "end": (future_slot + timedelta(minutes=25)).isoformat(),
                                    "work_seconds": 1200,
                                    "rest_seconds": 300,
                                    "duration_seconds": 1500,
                                },
                            }
                        ],
                        "sessions_to_cancel": [],
                        "steps_to_add": [
                            {
                                "step_id": new_step_id,
                                "task_id": str(task_id),
                                "title": "Bước mới",
                                "expected_output": "Hoàn tất bước mới",
                                "order_index": 2,
                                "estimated_base_seconds": 1200,
                            }
                        ],
                        "_meta": {},
                    },
                    feasibility={"status": "feasible", "confirmable": True},
                    explanation="Ok",
                )
            )
            await db.commit()

        async with sf() as db:
            st = await run_stale_proposal_sweep(db, now=now, limit=10)
            assert st.proposals_scanned == 1
            assert st.stale_count == 1
            assert st.audit_events_recorded == 1
            assert get_maintenance_worker_snapshot()["stale_pending_proposals"] == 1

            # Khi proposal được duyệt/rút khỏi pending, gauge phải về 0 ở chu kỳ tiếp theo
            row = await db.get(RescheduleProposal, prop_id)
            assert row is not None
            row.status = "approved"
            await db.commit()

            st2 = await run_stale_proposal_sweep(db, now=now, limit=10)
            assert st2.proposals_scanned == 0
            assert get_maintenance_worker_snapshot()["stale_pending_proposals"] == 0
    finally:
        await engine.dispose()
