"""Kiểm chứng làm tròn thời lượng phiên lên bội số 60 giây và căn mốc giờ về `:00` giây."""

from __future__ import annotations

from datetime import UTC, datetime, timedelta
from decimal import Decimal
from types import SimpleNamespace
from uuid import uuid4
from zoneinfo import ZoneInfo

import pytest

from app.core.config import settings
from app.models.execution import SessionRun
from app.models.session import Session as SessionRow
from app.models.step import Step as StepRow
from app.schemas.common import EstimationBasis, SessionSegment, TimeConstraint, TimeInterval
from app.schemas.draft import PlanningDraft, TaskSummary
from app.schemas.planning import CandidateStep
from app.schemas.settings import UserPreference
from app.schemas.task import Session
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
    _plan_step_sessions_with_constraints,
)
from app.services.reschedule.staleness import _interrupted_work_seconds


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
