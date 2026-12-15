"""Kiểm chứng làm tròn thời lượng phiên lên bội số 60 giây và căn mốc giờ về `:00` giây."""

from __future__ import annotations

from datetime import UTC, datetime, timedelta
from decimal import Decimal
from types import SimpleNamespace
from uuid import uuid4
from zoneinfo import ZoneInfo

import pytest

from app.core.config import settings
from app.core.database import make_engine, session_factory
from app.models.execution import SessionRun
from app.models.session import Session as SessionRow
from app.models.step import Step as StepRow
from app.schemas.common import EstimationBasis, SessionSegment, TimeConstraint, TimeInterval
from app.schemas.draft import PlanningDraft, TaskSummary
from app.schemas.planning import CandidateStep
from app.schemas.reschedule import (
    ApproveProposalRequest,
    CreateProposalRequest,
    ManualRescheduleEdits,
    ManualSessionMoveRequest,
    ProposalSourceRevisions,
)
from app.schemas.settings import UserPreference
from app.schemas.task import Session
from app.services import reschedule_service
from app.services.plan import helpers as plan_helpers
from app.services.planning.durations import (
    calculate_buffered_work,
    fit_session_to_slot,
    round_up_to_minute_dt,
    round_up_to_minute_seconds,
)
from app.services.planning.rescheduling import shift_elapsed_sessions
from app.services.planning.scheduling import ExtraSchedulingConstraints, schedule_candidate_sessions
from app.services.planning.work_progress import unscheduled_step_work
from app.services.reschedule.availability import (
    _find_free_slot,
    _find_free_slot_with_constraints,
    _plan_step_sessions_with_constraints,
)
from app.services.reschedule.staleness import _interrupted_work_seconds
from tests.test_issue74_uf6_reschedule_edge_cases import TZ_VN, _seed_edge_case_env


def test_round_up_helpers_and_fb22_buffer_cases() -> None:
    assert round_up_to_minute_seconds(-10) == 0
    assert round_up_to_minute_seconds(0) == 0
    assert round_up_to_minute_seconds(60) == 60
    assert round_up_to_minute_seconds(61) == 120

    exact = datetime(2026, 12, 15, 8, 15, 0, tzinfo=UTC)
    assert round_up_to_minute_dt(exact) == exact
    odd = datetime(2026, 12, 15, 8, 15, 1, 250000, tzinfo=UTC)
    assert round_up_to_minute_dt(odd) == datetime(2026, 12, 15, 8, 16, 0, tzinfo=UTC)

    # FB22: các ví dụ thực tế (0.95 * 1.2) không còn sinh giây lẻ
    assert calculate_buffered_work(900, 1.2, pace_multiplier=0.95) == 1080
    assert calculate_buffered_work(2100, 1.2, pace_multiplier=0.95) == 2400
    assert calculate_buffered_work(1080, 1.2, pace_multiplier=0.95) == 1260
    assert calculate_buffered_work(2700, 1.2, pace_multiplier=0.95) == 3120

    for base in (600, 900, 1200, 1500, 2100, 2700):
        for pace in (0.95, 1.0, 1.15, 1.35):
            adjusted = calculate_buffered_work(base, 1.0, pace_multiplier=pace)
            buffered = calculate_buffered_work(base, 1.2, pace_multiplier=pace)
            assert adjusted % 60 == 0
            assert buffered % 60 == 0
            assert buffered - adjusted >= 0


def test_fit_session_to_slot_minute_aligned_and_remainder() -> None:
    segs, work, rest, duration = fit_session_to_slot(
        remaining_work_seconds=3600,
        slot_seconds=3517,
        work_interval_seconds=1500,
        rest_interval_seconds=300,
    )
    assert work == 3000
    assert rest == 300
    assert duration == 3300
    assert duration <= 3517
    assert (3600 - work) % 60 == 0
    assert all(s.duration_seconds % 60 == 0 for s in segs)

    # Khe cắt giữa quãng thứ hai (3217s - 300s nghỉ = 2917s -> làm tròn xuống 2880s = 48 phút)
    segs_mid, work_mid, rest_mid, dur_mid = fit_session_to_slot(
        remaining_work_seconds=3600,
        slot_seconds=3217,
        work_interval_seconds=1500,
        rest_interval_seconds=300,
    )
    assert work_mid == 2880
    assert rest_mid == 300
    assert dur_mid == 3180
    assert dur_mid <= 3217
    assert (3600 - work_mid) % 60 == 0
    assert all(s.duration_seconds % 60 == 0 for s in segs_mid)

    # Khi caller trực tiếp truyền remaining_work lẻ nhưng không vừa trọn slot -> cắt theo bội số 60s
    segs2, work2, rest2, dur2 = fit_session_to_slot(
        remaining_work_seconds=2000,
        slot_seconds=2150,
        work_interval_seconds=1500,
        rest_interval_seconds=300,
    )
    assert work2 == 1800
    assert rest2 == 300
    assert dur2 == 2100
    assert all(s.duration_seconds % 60 == 0 for s in segs2)


def test_schedule_candidate_sessions_rounds_timestamps_and_durations_with_fb22() -> None:
    window_start = datetime(2026, 12, 15, 15, 1, 6, tzinfo=UTC)
    window_end = datetime(2026, 12, 15, 22, 0, 0, tzinfo=UTC)
    pref = UserPreference(
        revision=1,
        effective_revision=1,
        work_interval_seconds=1500,
        rest_interval_seconds=300,
        buffer_multiplier=1.2,
        reminder_offsets=[900],
        reminder_style="gentle",
    )
    fixed_start = datetime(2026, 12, 15, 15, 20, 32, tzinfo=UTC)
    fixed_end = datetime(2026, 12, 15, 15, 40, 17, tzinfo=UTC)
    fixed_legacy = Session(
        session_id="legacy_odd",
        step_id="legacy_step",
        title="Phiên cũ",
        scheduled_start=fixed_start,
        scheduled_end=fixed_end,
        micro_task_text="Mở tài liệu",
        work_seconds=1185,
        rest_seconds=0,
        duration_seconds=1185,
        schedule_revision=1,
        status="scheduled",
        start_state="waiting",
        start_decision_due_at=fixed_start + timedelta(minutes=15),
        segments=[SessionSegment(order_index=0, kind="work", duration_seconds=1185)],
    )
    steps = [
        CandidateStep(
            client_step_key=f"s{i}",
            title=f"Bước {i + 1}",
            expected_output="Hoàn thành",
            order_index=i,
            estimated_base_seconds=base,
            remaining_base_seconds=base,
            buffer_multiplier=1.2,
            estimation_basis=EstimationBasis(
                cognitive_group="analytical",
                pace_multiplier=0.95,
                buffer_multiplier=1.2,
                combined_effective_multiplier=1.14,
                sample_count=5,
                global_sample_count=5,
                shrinkage_weight=0.5,
                prior_pace=1.0,
                winsorized_count=0,
                outlier_excluded_count=0,
                formula="ceil(base * 0.95 * 1.2)",
                user_override_respected=True,
                plain_language_summary="Nhịp nhanh hơn 5% + dự phòng 20%",
            ),
            estimate_source="ai",
            status="pending",
        )
        for i, base in enumerate((900, 2100, 1080))
    ]
    sessions, report = schedule_candidate_sessions(
        steps=steps,
        effective_intervals=[TimeInterval(start_at=window_start, end_at=window_end)],
        fixed_sessions=[fixed_legacy],
        time_constraint=TimeConstraint(
            kind="deadline",
            start_at=window_start,
            deadline_at=window_end,
            input_timezone="UTC",
        ),
        pref=pref,
    )
    assert report.fully_scheduled is True
    assert report.required_seconds is not None and report.required_seconds % 60 == 0
    for idx, sess in enumerate(sessions):
        assert sess.scheduled_start.second == 0 and sess.scheduled_start.microsecond == 0
        assert sess.scheduled_end.second == 0 and sess.scheduled_end.microsecond == 0
        assert sess.work_seconds % 60 == 0
        assert sess.rest_seconds % 60 == 0
        assert sess.duration_seconds % 60 == 0
        assert all(seg.duration_seconds % 60 == 0 for seg in sess.segments)
        assert (
            sess.scheduled_end <= fixed_legacy.scheduled_start - timedelta(seconds=900)
            or sess.scheduled_start >= fixed_legacy.scheduled_end + timedelta(seconds=900)
        )
        if idx > 0:
            assert (sess.scheduled_start - sessions[idx - 1].scheduled_end).total_seconds() >= 900
    assert report.breakdown is not None and report.breakdown.summary_lines
    assert "giây" not in report.breakdown.summary_lines[0]


def test_unscheduled_step_work_and_interrupted_work_minute_rounded() -> None:
    rem = unscheduled_step_work(
        estimated_base=2400,
        remaining_base=2400,
        buffer=1.0,
        scheduled_work=0,
        historical_work=Decimal(345),
    )
    assert rem == 2100
    assert rem % 60 == 0

    owner_id = uuid4()
    step_id = uuid4()
    sess = SessionRow(
        user_id=owner_id,
        step_id=step_id,
        schedule_revision=1,
        title="Phiên dở",
        scheduled_start=datetime(2026, 12, 15, 9, 0, tzinfo=UTC),
        scheduled_end=datetime(2026, 12, 15, 9, 40, tzinfo=UTC),
        work_seconds=2400,
        rest_seconds=0,
        segments=[{"order_index": 0, "kind": "work", "duration_seconds": 2400}],
        duration_seconds=2400,
        status="incomplete",
    )
    run = SessionRun(
        user_id=owner_id,
        session_id=uuid4(),
        run_state="ended",
        started_at=datetime(2026, 12, 15, 9, 0, tzinfo=UTC),
        actual_work_seconds=345,
    )
    step = StepRow(
        id=step_id,
        user_id=owner_id,
        task_id=uuid4(),
        order_index=0,
        title="Bước dở",
        estimated_base_seconds=2400,
        remaining_base_seconds=2400,
        buffer_multiplier=1.0,
        estimation_basis=None,
        estimate_source="user_confirmed",
        status="active",
    )
    interrupted = _interrupted_work_seconds(sess, run, step)
    assert interrupted == 2100
    assert interrupted % 60 == 0


def test_plan_horizon_rounds_review_lead_to_minute(monkeypatch: pytest.MonkeyPatch) -> None:
    fake_now = datetime(2026, 12, 15, 8, 0, 6, 500000, tzinfo=UTC)
    monkeypatch.setattr(
        plan_helpers,
        "datetime_cls",
        lambda: SimpleNamespace(now=lambda tz=None: fake_now),
    )
    draft = PlanningDraft(
        draft_id=str(uuid4()),
        client_draft_id=str(uuid4()),
        stage="confirmed",
        summary_revision=1,
        planning_input_revision=1,
        input_source="text",
        summary=TaskSummary(
            title="Kiểm tra mốc horizon",
            can_plan=True,
            time_constraint=TimeConstraint(
                kind="deadline",
                start_at=datetime(2026, 12, 15, 8, 0, 0, tzinfo=UTC),
                deadline_at=datetime(2026, 12, 15, 20, 0, 0, tzinfo=UTC),
                input_timezone="UTC",
            ),
        ),
    )
    horizon = plan_helpers._horizon(draft, None)
    expected_lead_min = round_up_to_minute_dt(
        fake_now + timedelta(seconds=settings.PLANNING_REVIEW_LEAD_SECONDS)
    )
    assert horizon.start_at == expected_lead_min
    assert horizon.start_at.second == 0 and horizon.start_at.microsecond == 0


def test_uf6_shift_and_reschedule_helpers_align_starts_to_minutes() -> None:
    sess_start = datetime(2026, 12, 15, 7, 0, 0, tzinfo=UTC)
    sess_end = datetime(2026, 12, 15, 7, 25, 0, tzinfo=UTC)
    sess = Session(
        session_id="s_move",
        step_id="step_1",
        title="Phiên cần dời",
        scheduled_start=sess_start,
        scheduled_end=sess_end,
        micro_task_text="Bắt đầu 2 phút",
        work_seconds=1500,
        rest_seconds=0,
        duration_seconds=1500,
        schedule_revision=1,
        status="scheduled",
        start_state="waiting",
        start_decision_due_at=sess_start + timedelta(minutes=15),
        segments=[SessionSegment(order_index=0, kind="work", duration_seconds=1500)],
    )
    anchor = datetime(2026, 12, 15, 8, 5, 17, tzinfo=UTC)
    moved, _, all_shifted, deficit = shift_elapsed_sessions(
        sessions=[sess],
        allowed_task_ids=["task_1"],
        effective_intervals=[
            TimeInterval(
                start_at=datetime(2026, 12, 15, 8, 0, 0, tzinfo=UTC),
                end_at=datetime(2026, 12, 15, 10, 0, 0, tzinfo=UTC),
            )
        ],
        real_time_anchor=anchor,
        step_to_task_map={"step_1": "task_1"},
    )
    assert all_shifted is True and deficit == 0
    assert moved[0]["new_start"] == datetime(2026, 12, 15, 8, 21, 0, tzinfo=UTC)
    assert moved[0]["new_end"].second == 0

    free = [
        (
            datetime(2026, 12, 15, 9, 12, 41, tzinfo=UTC),
            datetime(2026, 12, 15, 11, 0, 0, tzinfo=UTC),
        )
    ]
    slot = _find_free_slot(
        free,
        [],
        datetime(2026, 12, 15, 9, 0, 0, tzinfo=UTC),
        1800,
    )
    assert slot == (
        datetime(2026, 12, 15, 9, 13, 0, tzinfo=UTC),
        datetime(2026, 12, 15, 9, 43, 0, tzinfo=UTC),
    )

    planned, rem, _ = _plan_step_sessions_with_constraints(
        target_work=1260,
        task_free=free,
        fixed_intervals=[],
        start_cursor=datetime(2026, 12, 15, 9, 12, 41, tzinfo=UTC),
        work_interval=1500,
        rest_interval=300,
        constraints=ExtraSchedulingConstraints(),
        daily_work_used={},
        local_tz=ZoneInfo("UTC"),
    )
    assert rem == 0
    assert planned[0][0] == datetime(2026, 12, 15, 9, 13, 0, tzinfo=UTC)
    assert planned[0][1] == datetime(2026, 12, 15, 9, 34, 0, tzinfo=UTC)
    assert planned[0][4] % 60 == 0


def test_exact_minute_grid_for_all_user_buffers() -> None:
    for minutes in range(1, 181):
        for percent in range(100, 201):
            # Oracle bằng số nguyên, độc lập với phép nhân Decimal trong scheduler.
            expected = (minutes * percent + 99) // 100 * 60
            assert calculate_buffered_work(minutes * 60, percent / 100) == expected


@pytest.mark.parametrize(("daily_limit", "expected"), [(630, [600, 600]), (1188, [1140, 60])])
def test_daily_limit_is_capacity_not_work_to_round_up(daily_limit, expected):
    start = datetime(2026, 12, 15, 8, tzinfo=UTC)
    free = [(start + timedelta(days=d), start + timedelta(days=d, hours=1)) for d in range(2)]
    planned, rem, _ = _plan_step_sessions_with_constraints(
        target_work=1200, task_free=free, fixed_intervals=[], start_cursor=start,
        work_interval=1500, rest_interval=300, daily_work_used={}, local_tz=ZoneInfo("UTC"),
        constraints=ExtraSchedulingConstraints(max_daily_work_seconds=daily_limit),
    )
    assert rem == 0
    assert [item[2] for item in planned] == expected
    assert all(item[2] <= daily_limit for item in planned)
    assert all(not edge.second for item in planned for edge in item[:2])
    assert fit_session_to_slot(1200, 59, 1500, 300)[1] == 0
    assert fit_session_to_slot(59, 1200, 1500, 300)[1] == 0


def test_legacy_move_rounds_before_checking_space_and_daily_limit():
    start = datetime(2026, 12, 15, 9, 12, 41, tzinfo=UTC)
    minute = start.replace(minute=13, second=0)
    end = minute + timedelta(minutes=18)
    assert _find_free_slot([(start, end)], [], start, 1026) == (minute, end)
    assert _find_free_slot([(start, end - timedelta(seconds=1))], [], start, 1026) is None
    assert _find_free_slot_with_constraints(
        [(start, end)], [], start, 1026, work_seconds=1026, daily_work_used={},
        constraints=ExtraSchedulingConstraints(max_daily_work_seconds=1079),
        local_tz=ZoneInfo("UTC"),
    ) is None


@pytest.mark.asyncio
@pytest.mark.parametrize("manual", [True, False])
async def test_legacy_session_only_changes_after_approval(manual):
    engine = make_engine("sqlite+aiosqlite:///:memory:")
    try:
        async with engine.begin() as conn:
            await conn.run_sync(SessionRow.metadata.create_all)
        async with session_factory(engine)() as db:
            now = datetime(2026, 12, 10, 8, tzinfo=TZ_VN)
            original = now + timedelta(hours=1)
            env = await _seed_edge_case_env(
                db, now_ref=now, task1_deadline=now + timedelta(days=2),
                task1_sessions=[(1, original, original + timedelta(seconds=1926), "scheduled")],
            )
            sid = env["t1_session_ids"][0]
            row = await db.get(SessionRow, sid)
            row.work_seconds = 1626
            row.rest_seconds = 300
            row.segments = [
                {"order_index": 0, "kind": "work", "duration_seconds": 1500},
                {"order_index": 1, "kind": "rest", "duration_seconds": 300},
                {"order_index": 2, "kind": "work", "duration_seconds": 126},
            ]
            await db.commit()
            uid, tid = str(env["user_id"]), str(env["task1_id"])
            dest = now.replace(hour=10)
            proposal = await reschedule_service.create_proposal(
                db, user_id=uid, idempotency_key="move-legacy-session", now=now,
                payload=CreateProposalRequest(
                    trigger_reason="user_reschedule", target_task_id=tid, allowed_task_ids=[tid],
                    expected_base_schedule_revision=1,
                    expected_source_revisions=ProposalSourceRevisions(
                        task=1, schedule=1, availability=1, settings=1, calendar=1,
                    ),
                    manual_edits=ManualRescheduleEdits(session_moves=[
                        ManualSessionMoveRequest(session_id=str(sid), target_start=dest),
                    ]) if manual else None,
                    request_text=None if manual else "Đổi sang 10:00",
                ),
            )
            move, = proposal.proposed_changes.sessions_to_move
            assert (move.to_start, move.to_end) == (dest, dest + timedelta(minutes=33))
            assert row.scheduled_start == original and row.duration_seconds == 1926
            assert row.segments[-1]["duration_seconds"] == 126
            await reschedule_service.approve_proposal(
                db, user_id=uid, proposal_id=proposal.proposal_id,
                idempotency_key="approve-legacy-session", now=now,
                payload=ApproveProposalRequest(
                    expected_proposal_revision=proposal.proposal_revision,
                    expected_base_schedule_revision=proposal.base_schedule_revision,
                    expected_source_revisions=proposal.source_revisions,
                ),
            )
            await db.refresh(row)
            assert (row.scheduled_start, row.scheduled_end) == (move.to_start, move.to_end)
            assert (row.work_seconds, row.rest_seconds, row.duration_seconds) == (1680, 300, 1980)
            assert [seg["duration_seconds"] for seg in row.segments] == [1500, 300, 180]
    finally:
        await engine.dispose()
