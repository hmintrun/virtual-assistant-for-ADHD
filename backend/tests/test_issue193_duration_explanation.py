from datetime import UTC, datetime, timedelta

import pytest

from app.schemas.common import TimeConstraint, TimeInterval
from app.schemas.planning import CandidateStep
from app.schemas.settings import UserPreference
from app.services.scheduler_engine import schedule_candidate_sessions


def measure(works, minutes, rest=300, buffer=1.0):
    start = datetime(2026, 12, 14, 9, 0, tzinfo=UTC)
    end = start + timedelta(minutes=minutes)
    pref = UserPreference(
        revision=1,
        effective_revision=1,
        work_interval_seconds=1500,
        rest_interval_seconds=rest,
        buffer_multiplier=buffer,
        reminder_offsets=[900],
        reminder_style="gentle",
    )
    steps = [
        CandidateStep(
            client_step_key=f"k{i}",
            title=f"Bước {i + 1}",
            expected_output="Ghi chú",
            order_index=i,
            estimated_base_seconds=n,
            remaining_base_seconds=n,
            buffer_multiplier=buffer,
            estimate_source="user_confirmed",
            status="pending",
        )
        for i, n in enumerate(works)
    ]
    return schedule_candidate_sessions(
        steps=steps,
        effective_intervals=[TimeInterval(start_at=start, end_at=end)],
        fixed_sessions=[],
        time_constraint=TimeConstraint(
            kind="deadline", start_at=start, deadline_at=end, input_timezone="UTC"
        ),
        pref=pref,
    )


@pytest.mark.parametrize(
    "work,minutes,rest,buffer,expected,details",
    [
        (
            [2520, 2520, 2520, 2580],
            300,
            360,
            1.0,
            11580,
            ["193 phút", "169 phút làm việc", "24 phút nghỉ"],
        ),
        ([901], 30, 300, 1.2, 1082, ["18 phút 2 giây", "15 phút 1 giây", "3 phút 1 giây"]),
        ([1080], 30, 300, 1.0, 1080, ["18 phút"]),
        ([1500], 25, 0, 1.0, 1500, ["25 phút"]),
    ],
)
def test_consistent_total(work, minutes, rest, buffer, expected, details):
    sessions, f = measure(work, minutes, rest, buffer)
    assert f.required_seconds == sum(x.duration_seconds for x in sessions) == expected
    assert f.deficit_seconds == f.unscheduled_seconds == 0
    assert all(detail in f.breakdown.summary_lines[0] for detail in details)
    assert f.breakdown.net_available_seconds == f.available_seconds


def test_gap_is_not_the_deficit():
    sessions, f = measure([540, 540], 30)
    assert not f.fully_scheduled and f.deficit_seconds == 0 and f.unscheduled_seconds == 180
    assert f.required_seconds is None
    assert sum(s.work_seconds for s in sessions) == 900
    reason = f.blocking_reasons[0].message
    assert "3 phút" in reason and "15 phút" in reason and "chuyển tiếp" in reason
    assert "thiếu 15 phút" not in reason.lower()
    assert reason in f.breakdown.summary_lines


def test_real_shortage_before_deadline():
    _, f = measure([2700], 30)
    assert f.deficit_seconds == 900 and f.unscheduled_seconds == 1200
    reason = f.blocking_reasons[0].message
    assert all(t in reason for t in ["15 phút", "30 phút", "45 phút", "trước hạn"])
    assert reason in f.breakdown.summary_lines
