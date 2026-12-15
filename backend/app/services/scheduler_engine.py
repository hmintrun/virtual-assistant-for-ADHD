"""Scheduler Engine: Facade trung tâm cho toàn bộ lõi thuật toán lập lịch và thích ứng.

Tuân thủ kiến trúc phân tách trách nhiệm (Hybrid Architecture):
- Thuật toán Python đảm nhận 100% các phép toán thời gian, khoảng rảnh, chia phiên, kiểm tra gap và thích ứng.
- Không phụ thuộc vào LLM, không gọi API bên ngoài, không mở DB transaction dài.
- Tiếp nhận và trả về các cấu trúc dữ liệu / Pydantic schemas chuẩn hóa.
"""

from __future__ import annotations

from app.services.planning.adaptation import (
    COGNITIVE_GROUPS,
    classify_cognitive_group,
    evaluate_buffer_adaptation,
    evaluate_pace_and_buffer,
)
from app.services.planning.availability import (
    compute_effective_free_intervals,
    compute_raw_free_intervals,
    extract_external_calendar_and_manual_busy,
)
from app.services.planning.calendar_ingestion import (
    CalendarIngestionResult,
    clip_busy_interval,
    ingest_calendar_sources,
    merge_busy_intervals,
    normalize_google_event,
)
from app.services.planning.durations import (
    build_session_segments,
    calculate_buffered_work,
    prepare_step_durations,
    round_up_to_minute_dt,
    round_up_to_minute_seconds,
)
from app.services.planning.rescheduling import shift_elapsed_sessions
from app.services.planning.scheduling import (
    ExtraSchedulingConstraints,
    compute_feasibility_recovery,
    compute_task_priority_key,
    compute_time_budget_breakdown,
    estimate_extra_free_seconds_per_day,
    find_earliest_feasible_end_at,
    order_steps_by_priority,
    parse_extra_requirements,
    schedule_candidate_sessions,
    serialize_extra_constraints,
    subtract_fixed_session_gaps,
)
from app.services.planning.validation import (
    SessionStartFeasibilityResult,
    validate_planning_prerequisites,
    validate_session_start_feasibility,
)

__all__ = [
    "CalendarIngestionResult",
    "clip_busy_interval",
    "ingest_calendar_sources",
    "merge_busy_intervals",
    "normalize_google_event",
    "build_session_segments",
    "calculate_buffered_work",
    "compute_effective_free_intervals",
    "compute_raw_free_intervals",
    "extract_external_calendar_and_manual_busy",
    "compute_feasibility_recovery",
    "compute_time_budget_breakdown",
    "ExtraSchedulingConstraints",
    "compute_task_priority_key",
    "estimate_extra_free_seconds_per_day",
    "COGNITIVE_GROUPS",
    "classify_cognitive_group",
    "evaluate_buffer_adaptation",
    "evaluate_pace_and_buffer",
    "find_earliest_feasible_end_at",
    "order_steps_by_priority",
    "parse_extra_requirements",
    "prepare_step_durations",
    "round_up_to_minute_dt",
    "round_up_to_minute_seconds",
    "schedule_candidate_sessions",
    "serialize_extra_constraints",
    "shift_elapsed_sessions",
    "subtract_fixed_session_gaps",
    "validate_planning_prerequisites",
    "SessionStartFeasibilityResult",
    "validate_session_start_feasibility",
]
