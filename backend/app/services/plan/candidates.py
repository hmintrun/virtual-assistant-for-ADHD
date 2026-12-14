"""Tạo, đọc, xếp lịch và kiểm tra khả thi Candidate UF2."""

from __future__ import annotations

import json
import math
from collections.abc import Sequence
from datetime import UTC, datetime, timedelta
from itertools import pairwise
from typing import Any
from uuid import UUID, uuid4

from pydantic import ValidationError
from sqlalchemy import select, update
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.config import settings
from app.core.errors import AppError
from app.models.calendar import PlanningContext as PlanningContextRow
from app.models.planning import PlanCandidate as CandidateRow
from app.models.planning import PlanningDraft as DraftRow
from app.schemas.calendar import CalendarContext
from app.schemas.common import (
    BlockingReason,
    CalendarContextRef,
    CandidateRef,
    EstimationBasis,
    FieldError,
    SourceRevisions,
    TimeConstraint,
    TimeInterval,
)
from app.schemas.draft import PlanningDraft
from app.schemas.planning import (
    ApplyDeadlineSuggestionRequest,
    CandidateStep,
    CandidateVerificationScope,
    FeasibilityReport,
    GenerateCandidateRequest,
    PlanCandidate,
)
from app.schemas.task import (
    TaskDecompositionResult,
)
from app.services import draft_service, settings_service
from app.services.ai.sanitization import sanitize_uf2_estimation_rationale
from app.services.draft.persistence import decomposition_fingerprint
from app.services.plan._facade import (
    datetime_cls,
    get_ai_service,
    get_concrete_issues_fn,
    get_sources_fn,
)
from app.services.plan.contexts import _context_row
from app.services.plan.enrichment import _enrich_candidate_sessions
from app.services.plan.helpers import (
    PlanningSources,
    _candidate_lock,
    _error,
    _full_project_end,
    _hash,
    _horizon,
    _invalid,
    _lock_user,
    _read_draft,
    _receipt,
    _record,
    _require_draft,
    _update_draft,
    _uuid,
)
from app.services.planning.adaptation import (
    apply_estimation_buffer,
    classify_cognitive_group,
    evaluate_pace_and_buffer,
)
from app.services.planning.complexity import classify_task_complexity
from app.services.planning.scheduling import (
    _candidate_duration_line,
    _resolve_tz,
    parse_extra_requirements,
)
from app.services.scheduler_engine import (
    calculate_buffered_work,
    compute_effective_free_intervals,
    compute_feasibility_recovery,
    compute_raw_free_intervals,
    compute_time_budget_breakdown,
    extract_external_calendar_and_manual_busy,
    ingest_calendar_sources,
    schedule_candidate_sessions,
    subtract_fixed_session_gaps,
)

_USER_ESTIMATE_RATIONALE = "Thời lượng do bạn tự ước lượng."


def _has_decomposition_edits(row: CandidateRow) -> bool:
    return (
        row.feasibility.get("_decomposition_edited") is True
        or row.previous_snapshot is not None
        or any(step.get("estimate_source") == "user_confirmed" for step in row.steps)
    )


def _reuse_fingerprint(row: CandidateRow, draft: PlanningDraft, current: str) -> str | None:
    if "_decomposition_fingerprint" in row.feasibility:
        stored = row.feasibility["_decomposition_fingerprint"]
        return stored if isinstance(stored, str) else None
    # Snapshot trước #96 chỉ chứng minh được cùng ngữ nghĩa khi bản tóm tắt
    # và đề xuất bước gốc vẫn khớp.
    if (
        row.source_summary_revision == draft.summary_revision
        and row.user_step_proposal == draft.user_step_proposal
    ):
        return current
    return None


async def _candidate_pace_basis(
    db: AsyncSession, user_id: str, buffer: float
) -> dict[str, EstimationBasis]:
    samples = await settings_service.collect_buffer_step_samples(
        db, owner=draft_service.resolve_user_uuid(user_id)
    )
    evaluated = evaluate_pace_and_buffer(samples, buffer)
    return {
        group: EstimationBasis.model_validate(basis)
        for group, basis in evaluated["estimation_basis_by_group"].items()
    }


def _with_step_buffer_fields(step: CandidateStep) -> CandidateStep:
    """Tính thời gian đệm và điền lý do thiếu trên snapshot cũ."""
    buffered = calculate_buffered_work(
        step.estimated_base_seconds, step.buffer_multiplier, pace_multiplier=step.pace_multiplier
    )
    adjusted_base = calculate_buffered_work(
        step.estimated_base_seconds, 1.0, pace_multiplier=step.pace_multiplier
    )
    basis = step.estimation_basis
    if basis is not None and basis.buffer_multiplier != step.buffer_multiplier:
        basis = EstimationBasis.model_validate(
            apply_estimation_buffer(basis.model_dump(), step.buffer_multiplier)
        )
    rationale = step.estimation_rationale
    if not (rationale or "").strip():
        rationale = (
            _USER_ESTIMATE_RATIONALE
            if step.estimate_source == "user_confirmed"
            else sanitize_uf2_estimation_rationale(
                None,
                title=step.title,
                expected_output=step.expected_output,
                estimated_base_seconds=step.estimated_base_seconds,
            )
        )
    return step.model_copy(
        update={
            "buffered_work_seconds": buffered,
            "buffer_extra_seconds": buffered - adjusted_base,
            "estimation_basis": basis,
            "estimation_rationale": rationale,
        }
    )


def _extract_feasibility_and_reasoning(
    raw_feasibility: Any,
    *,
    existing_reasoning: str | None = None,
) -> tuple[dict[str, Any], str | None]:
    """Tách metadata nội bộ trước khi validate FeasibilityReport."""
    stored = raw_feasibility if isinstance(raw_feasibility, dict) else {}
    clean_feas = {key: value for key, value in stored.items() if not key.startswith("_")}
    reason = stored.get("_plan_reasoning")
    popped_str = reason if isinstance(reason, str) else None
    resolved = existing_reasoning if existing_reasoning is not None else popped_str
    return clean_feas, resolved


def _candidate_payload(data: dict[str, Any]) -> dict[str, Any]:
    """Đọc snapshot cũ tại biên, không đổi receipt hoặc áp dụng lại nghiệp vụ."""
    data = json.loads(json.dumps(data, default=str))
    parts = data.pop("planning_parts", [])
    part_order = {p["client_part_key"]: p["order_index"] for p in parts}
    steps = data.get("steps", [])
    legacy = any("client_part_key" in step for step in steps)
    if (
        parts
        or legacy
        or data.get("feasibility", {}).get("verification_scope", {}).get("scope_type")
        == "candidate_parts"
    ):
        data["stale"] = True
    selected_parts = set(
        data.get("feasibility", {}).get("verification_scope", {}).get("client_part_keys", [])
    )
    selected_steps = [
        step["client_step_key"]
        for step in steps
        if not selected_parts or step.get("client_part_key") in selected_parts
    ]
    if legacy:
        steps.sort(
            key=lambda item: (
                part_order.get(item.get("client_part_key"), 0),
                item["order_index"],
                item["client_step_key"],
            )
        )
    for index, step in enumerate(steps):
        step.pop("client_part_key", None)
        for key in list(step):
            if key.startswith("_"):
                step.pop(key)
        if legacy:
            step["order_index"] = index
    data["steps"] = [
        _with_step_buffer_fields(CandidateStep.model_validate(step)).model_dump(mode="json")
        for step in steps
    ]
    remaining = [
        p.get("unexpanded_scope") or p.get("scope_description", "")
        for p in parts
        if p.get("decomposition_state") != "complete"
    ]
    data.setdefault("unexpanded_scope", "\n".join(filter(None, remaining)) or None)
    data.setdefault("decomposition_state", "partial" if data["unexpanded_scope"] else "complete")
    stored_feasibility = data.get("feasibility") or {}
    reused_from = stored_feasibility.get("_reused_from_candidate_id")
    if isinstance(reused_from, str):
        data.setdefault("reused_from_candidate_id", reused_from)
        data.setdefault("decomposition_reused", True)
    report, resolved_reasoning = _extract_feasibility_and_reasoning(
        stored_feasibility,
        existing_reasoning=data.get("plan_reasoning"),
    )
    data["feasibility"] = report
    data["plan_reasoning"] = resolved_reasoning
    scope = report.get("verification_scope", {})
    if scope.get("scope_type") == "candidate_parts":
        scope["scope_type"] = "candidate_steps"
        scope["client_step_keys"] = selected_steps
    scope.pop("client_part_keys", None)
    report.pop("unestimated_part_ids", None)
    report.pop("unplanned_part_ids", None)
    return data


def _candidate_schema(row: CandidateRow, draft_id: str) -> PlanCandidate:
    if not row.steps:
        raise _error("SOURCE_CHANGED", "Phương án cũ chưa đủ dữ liệu; cần tạo lại.")
    return PlanCandidate.model_validate(
        _candidate_payload(
            dict(
                candidate_id=str(row.id),
                draft_id=draft_id,
                source_summary_revision=row.source_summary_revision,
                source_planning_input_revision=row.source_planning_input_revision,
                review_revision=row.review_revision,
                decomposition_state=row.decomposition_state,
                unexpanded_scope=row.unexpanded_scope,
                steps=row.steps,
                sessions=row.sessions,
                planning_horizon=row.planning_horizon,
                source_revisions=row.source_revisions,
                min_inter_session_gap_seconds=row.min_inter_session_gap_seconds,
                feasibility=row.feasibility,
                stale=row.schema_version < 2,
                can_undo=row.previous_snapshot is not None,
                user_step_proposal=row.user_step_proposal,
            )
        )
    )


async def _read_candidate(
    db: AsyncSession, user_id: str, candidate_id: str
) -> tuple[CandidateRow, PlanningDraft, PlanCandidate]:
    row = await db.scalar(
        select(CandidateRow)
        .where(
            CandidateRow.id == _uuid(candidate_id),
            CandidateRow.user_id == draft_service.resolve_user_uuid(user_id),
        )
        .execution_options(populate_existing=True)
    )
    if row is None:
        raise _error("RESOURCE_NOT_FOUND", "Không tìm thấy phương án.", 404, "reload")
    _, draft = await _read_draft(db, user_id, str(row.draft_id))
    return row, draft, _candidate_schema(row, draft.draft_id)


async def get_candidate_by_id(
    *, user_id: str, candidate_id: str, db: AsyncSession
) -> PlanCandidate:
    _, draft, candidate = await _read_candidate(db, user_id, candidate_id)
    try:
        _require_draft(
            draft, candidate.source_summary_revision, candidate.source_planning_input_revision
        )
        source = await get_sources_fn()(
            db,
            user_id,
            draft,
            candidate.planning_horizon,
            context_ref=candidate.source_revisions.calendar_context,
            read_only=True,
        )
        stale = candidate.stale or source.revisions != candidate.source_revisions
    except AppError:
        stale = True
    if not stale:
        return candidate
    return candidate.model_copy(
        update={
            "stale": True,
            "feasibility": FeasibilityReport(
                status="not_checked",
                fully_scheduled=False,
                verification_scope=candidate.feasibility.verification_scope,
                blocking_reasons=[
                    BlockingReason(
                        code="SOURCE_CHANGED",
                        message="Nguồn lập lịch đã đổi. Hãy tính lại phương án từ dữ liệu hiện tại.",
                    )
                ],
            ),
        }
    )


def _micro_tasks(row: CandidateRow) -> dict[str, str]:
    return {
        item["client_step_key"]: item.get("_micro_task_text", f"Chuẩn bị cho bước: {item['title']}")
        for item in row.steps
    }


def _candidate_values(
    candidate: PlanCandidate,
    micro_tasks: dict[str, str],
    *,
    user_selected_step_keys: list[str] | None = None,
    decomposition_metadata: dict[str, Any] | None = None,
) -> dict[str, Any]:
    data = candidate.model_dump(mode="json")
    feasibility_json = dict(data["feasibility"])
    if decomposition_metadata is not None:
        for key in (
            "_decomposition_fingerprint", "_decomposition_edited", "_decomposition_force_digest",
        ):
            if key in decomposition_metadata:
                feasibility_json[key] = decomposition_metadata[key]
    if candidate.reused_from_candidate_id is not None:
        feasibility_json["_reused_from_candidate_id"] = candidate.reused_from_candidate_id
    if candidate.plan_reasoning is not None:
        feasibility_json["_plan_reasoning"] = candidate.plan_reasoning
    if user_selected_step_keys is not None:
        feasibility_json["_user_selected_step_keys"] = list(user_selected_step_keys)
    return {
        "source_summary_revision": candidate.source_summary_revision,
        "source_planning_input_revision": candidate.source_planning_input_revision,
        "review_revision": candidate.review_revision,
        "decomposition_state": candidate.decomposition_state,
        "unexpanded_scope": candidate.unexpanded_scope,
        "schema_version": 2,
        "steps": [
            {
                **item,
                "_micro_task_text": micro_tasks.get(
                    item["client_step_key"], f"Chuẩn bị cho bước: {item['title']}"
                ),
            }
            for item in data["steps"]
        ],
        "sessions": data["sessions"],
        "planning_horizon": data["planning_horizon"],
        "source_revisions": data["source_revisions"],
        "feasibility": feasibility_json,
        "min_inter_session_gap_seconds": candidate.min_inter_session_gap_seconds,
        "user_step_proposal": candidate.user_step_proposal,
    }


def _selection(steps: list[CandidateStep], selected: list[str] | None) -> list[str]:
    ordered = [item.client_step_key for item in sorted(steps, key=lambda item: item.order_index)]
    if selected is None:
        return ordered
    if len(set(selected)) != len(selected) or not set(selected).issubset(ordered):
        raise _invalid(
            "Bước được chọn bị trùng hoặc không có trong phương án.", "selected_step_keys"
        )
    result = [key for key in ordered if key in selected]
    if result != ordered[: len(result)]:
        raise _invalid("Các bước tuần tự; phải chọn từ bước đầu.", "selected_step_keys")
    return result


def _resolve_candidate_step_selection(
    cand_row: CandidateRow,
    candidate: PlanCandidate,
    *,
    original_full_end: datetime,
) -> tuple[list[str], list[str] | None]:
    """Khôi phục đúng phạm vi bước do người dùng chọn, tách bạch với lát cắt rolling horizon."""
    all_keys = [
        step.client_step_key
        for step in sorted(candidate.steps, key=lambda step: step.order_index)
    ]
    raw_feas = cand_row.feasibility if isinstance(cand_row.feasibility, dict) else {}
    stored_user_sel = raw_feas.get("_user_selected_step_keys")
    if isinstance(stored_user_sel, list) and stored_user_sel:
        selected = _selection(candidate.steps, [str(key) for key in stored_user_sel])
        return selected, selected

    scope = candidate.feasibility.verification_scope
    scope_keys = (
        list(scope.client_step_keys)
        if isinstance(scope, CandidateVerificationScope)
        else list(all_keys)
    )
    unscheduled = set(candidate.feasibility.unscheduled_step_keys or [])
    was_horizon_sliced = (
        original_full_end > candidate.planning_horizon.end_at
        and not candidate.unexpanded_scope
        and len(scope_keys) < len(all_keys)
        and (
            candidate.feasibility.extension_candidate_at is not None
            or bool(unscheduled - set(scope_keys))
        )
    )
    if scope_keys and len(scope_keys) < len(all_keys) and not was_horizon_sliced:
        selected = _selection(candidate.steps, scope_keys)
        return selected, selected
    return all_keys, None


def _reschedule(
    candidate: PlanCandidate,
    source: PlanningSources,
    micro_tasks: dict[str, str],
    selected: list[str],
    *,
    full_end: datetime | None = None,
    extra_requirements: Sequence[str] | None = None,
    allow_horizon_slice: bool = False,
) -> PlanCandidate:
    horizon = candidate.planning_horizon
    updated_steps = [_with_step_buffer_fields(item) for item in candidate.steps]
    steps = [item for item in updated_steps if item.client_step_key in selected]
    free = compute_effective_free_intervals(
        source.availability,
        horizon.start_at,
        horizon.end_at,
        calendar_context=source.context,
        manual_busy=source.context.manual_busy_intervals,
        fixed_sessions=source.fixed_sessions,
        proactive_event_ids=source.proactive_event_ids,
    )
    tc = TimeConstraint(
        kind="window",
        start_at=horizon.start_at,
        finish_by_at=horizon.end_at,
        input_timezone=source.availability.timezone,
    )
    sessions, report = schedule_candidate_sessions(
        steps,
        free,
        source.fixed_sessions,
        tc,
        source.preferences,
        horizon_days=max(1, math.ceil((horizon.end_at - horizon.start_at).total_seconds() / 86400)),
        min_gap_seconds=candidate.min_inter_session_gap_seconds,
        extra_requirements=extra_requirements,
        availability=source.availability,
        calendar_context=source.context,
        manual_busy=source.context.manual_busy_intervals,
        proactive_event_ids=source.proactive_event_ids,
    )
    step1_overflow_first_horizon = False
    evaluated_full_horizon = False
    if (
        allow_horizon_slice
        and full_end is not None
        and full_end > horizon.end_at
        and not report.fully_scheduled
    ):
        evaluated_full_horizon = True
        full_free = compute_effective_free_intervals(
            source.availability,
            horizon.start_at,
            full_end,
            calendar_context=source.context,
            manual_busy=source.context.manual_busy_intervals,
            fixed_sessions=source.fixed_sessions,
            proactive_event_ids=source.proactive_event_ids,
        )
        full_tc = TimeConstraint(
            kind="window",
            start_at=horizon.start_at,
            finish_by_at=full_end,
            input_timezone=source.availability.timezone,
        )
        _, full_report = schedule_candidate_sessions(
            steps,
            full_free,
            source.fixed_sessions,
            full_tc,
            source.preferences,
            horizon_days=max(1, math.ceil((full_end - horizon.start_at).total_seconds() / 86400)),
            min_gap_seconds=candidate.min_inter_session_gap_seconds,
            extra_requirements=extra_requirements,
            availability=source.availability,
            calendar_context=source.context,
            manual_busy=source.context.manual_busy_intervals,
            proactive_event_ids=source.proactive_event_ids,
        )
        ordered_steps = sorted(steps, key=lambda item: item.order_index)
        visible_step_keys: list[str] = []
        for step in ordered_steps:
            expected_work = (
                calculate_buffered_work(
                    step.remaining_base_seconds, step.buffer_multiplier, pace_multiplier=step.pace_multiplier
                )
                if step.remaining_base_seconds
                else 0
            )
            scheduled_work = sum(
                item.work_seconds
                for item in sessions
                if item.client_step_key == step.client_step_key
            )
            if scheduled_work == expected_work:
                visible_step_keys.append(step.client_step_key)
            else:
                break
        visible_sessions = [
            item for item in sessions if item.client_step_key in visible_step_keys
        ]
        constraints_obj = parse_extra_requirements(extra_requirements)
        local_tz = _resolve_tz(source.availability.timezone)
        ext_busy_14d = extract_external_calendar_and_manual_busy(
            calendar_context=source.context,
            manual_busy=source.context.manual_busy_intervals,
            proactive_event_ids=source.proactive_event_ids,
        )
        fixed_14d = [
            (s.scheduled_start.astimezone(UTC), s.scheduled_end.astimezone(UTC))
            for s in source.fixed_sessions
            if s.status not in ("cancelled", "skipped")
        ]
        raw_14d = compute_raw_free_intervals(source.availability, horizon.start_at, horizon.end_at)
        if full_report.fully_scheduled and visible_step_keys:
            sessions = visible_sessions
            visible_steps_list = [s for s in ordered_steps if s.client_step_key in visible_step_keys]
            slice_base = sum(
                calculate_buffered_work(s.remaining_base_seconds, 1.0, pace_multiplier=s.pace_multiplier)
                for s in visible_steps_list
                if s.remaining_base_seconds
            )
            slice_buffered = sum(
                calculate_buffered_work(
                    s.remaining_base_seconds, s.buffer_multiplier, pace_multiplier=s.pace_multiplier
                )
                if s.remaining_base_seconds
                else 0
                for s in visible_steps_list
            )
            slice_breakdown = compute_time_budget_breakdown(
                raw_free_intervals=raw_14d,
                external_busy_intervals=ext_busy_14d,
                fixed_session_intervals=fixed_14d,
                min_gap_seconds=candidate.min_inter_session_gap_seconds,
                work_interval_seconds=source.preferences.work_interval_seconds,
                constraints=constraints_obj,
                local_tz=local_tz,
                base_work_seconds=slice_base,
                buffered_work_seconds=slice_buffered,
                scheduled_rest_seconds=sum(item.rest_seconds for item in visible_sessions),
                buffer_multiplier=source.preferences.buffer_multiplier,
                deficit_seconds=0,
                unscheduled_seconds=0,
                status="feasible",
            )
            report = report.model_copy(
                update={
                    "status": "feasible",
                    "fully_scheduled": True,
                    "verification_scope": CandidateVerificationScope(
                        client_step_keys=visible_step_keys,
                        planning_horizon=horizon,
                    ),
                    "required_seconds": sum(item.duration_seconds for item in visible_sessions),
                    "available_seconds": report.available_seconds,
                    "deficit_seconds": 0,
                    "unscheduled_seconds": 0,
                    "blocking_reasons": [],
                    "unscheduled_step_keys": [],
                    "extension_candidate_at": visible_sessions[-1].scheduled_end
                    if visible_sessions
                    else None,
                    "applied_extra_constraints": report.applied_extra_constraints,
                    "breakdown": slice_breakdown,
                }
            )
        else:
            sessions = visible_sessions
            if full_report.fully_scheduled and not visible_step_keys:
                step1_overflow_first_horizon = True
                fallback_status = "search_inconclusive"
                fallback_reasons = [
                    BlockingReason(
                        code="FRAGMENTED_FREE_SLOTS",
                        message="Bước đầu tiên vượt quá quỹ thời gian của chặng 14 ngày đầu; cần chia nhỏ bước đầu tiên hơn nữa.",
                    )
                ]
                fallback_unscheduled = report.unscheduled_seconds
                fallback_unscheduled_keys = report.unscheduled_step_keys
                step1 = ordered_steps[0]
                step1_base = (
                    calculate_buffered_work(
                        step1.remaining_base_seconds, 1.0, pace_multiplier=step1.pace_multiplier
                    )
                    if step1.remaining_base_seconds
                    else 0
                )
                step1_buffered = (
                    calculate_buffered_work(
                        step1.remaining_base_seconds, step1.buffer_multiplier, pace_multiplier=step1.pace_multiplier
                    )
                    if step1.remaining_base_seconds
                    else 0
                )
                fallback_breakdown = compute_time_budget_breakdown(
                    raw_free_intervals=raw_14d,
                    external_busy_intervals=ext_busy_14d,
                    fixed_session_intervals=fixed_14d,
                    min_gap_seconds=candidate.min_inter_session_gap_seconds,
                    work_interval_seconds=source.preferences.work_interval_seconds,
                    constraints=constraints_obj,
                    local_tz=local_tz,
                    base_work_seconds=step1_base,
                    buffered_work_seconds=step1_buffered,
                    scheduled_rest_seconds=0,
                    buffer_multiplier=source.preferences.buffer_multiplier,
                    deficit_seconds=0,
                    unscheduled_seconds=fallback_unscheduled or 0,
                    status="search_inconclusive",
                    extra_summary_notes=(
                        "Bước đầu tiên vượt quá quỹ thời gian của chặng 14 ngày đầu; cần chia nhỏ bước đầu tiên hơn nữa.",
                    ),
                )
            else:
                fallback_status = full_report.status
                fallback_reasons = full_report.blocking_reasons
                fallback_unscheduled = full_report.unscheduled_seconds
                fallback_unscheduled_keys = full_report.unscheduled_step_keys
                fallback_breakdown = full_report.breakdown
                if (
                    fallback_breakdown is not None
                    and full_end > horizon.end_at
                    and fallback_breakdown.net_available_seconds != report.available_seconds
                ):
                    horizon_scope_note = (
                        "Số liệu phân rã quỹ giờ ở trên tính trên toàn bộ kỳ hạn, "
                        "còn quỹ khả dụng tức thời giữ theo chặng 14 ngày đầu."
                    )
                    if horizon_scope_note not in fallback_breakdown.summary_lines:
                        fallback_breakdown = fallback_breakdown.model_copy(
                            update={
                                "summary_lines": [
                                    *fallback_breakdown.summary_lines,
                                    horizon_scope_note,
                                ]
                            }
                        )
            report = report.model_copy(
                update={
                    "status": fallback_status,
                    "fully_scheduled": False,
                    "required_seconds": None,
                    "verification_scope": CandidateVerificationScope(
                        client_step_keys=visible_step_keys or selected,
                        planning_horizon=horizon,
                    ),
                    "available_seconds": report.available_seconds,
                    "deficit_seconds": full_report.deficit_seconds,
                    "unscheduled_seconds": fallback_unscheduled,
                    "unscheduled_step_keys": fallback_unscheduled_keys,
                    "blocking_reasons": fallback_reasons,
                    "extension_candidate_at": None,
                    "applied_extra_constraints": report.applied_extra_constraints,
                    "breakdown": fallback_breakdown,
                }
            )
    if report.fully_scheduled:
        report = report.model_copy(
            update={
                "earliest_feasible_end_at": None,
                "suggested_extra_free_seconds_per_day": None,
            }
        )
    else:
        horizon_only_overflow = step1_overflow_first_horizon or (
            not evaluated_full_horizon
            and full_end is not None
            and full_end > horizon.end_at
        )
        recovery_end = (
            horizon.end_at
            if horizon_only_overflow
            else max(horizon.end_at, full_end or horizon.end_at)
        )
        earliest_end, extra_per_day = compute_feasibility_recovery(
            report,
            steps,
            source.availability,
            source.fixed_sessions,
            horizon.start_at,
            recovery_end,
            source.preferences,
            calendar_context=source.context,
            manual_busy=source.context.manual_busy_intervals,
            min_gap_seconds=candidate.min_inter_session_gap_seconds,
            extra_requirements=extra_requirements,
            input_timezone=source.availability.timezone,
            skip_deadline_extension=horizon_only_overflow,
            proactive_event_ids=source.proactive_event_ids,
            first_horizon_days=settings.MAX_PLANNING_HORIZON_DAYS,
            require_all_within_first_horizon=True,
        )
        report = report.model_copy(
            update={
                "earliest_feasible_end_at": earliest_end,
                "suggested_extra_free_seconds_per_day": extra_per_day,
            }
        )
    sessions = [
        item.model_copy(
            update={
                "micro_task_text": micro_tasks.get(item.client_step_key, item.micro_task_text),
                "micro_task_seconds": source.preferences.micro_task_seconds,
            }
        )
        for item in sessions
    ]
    report = report.model_copy(update={"unexpanded_scope": candidate.unexpanded_scope})
    return candidate.model_copy(
        update={"steps": updated_steps, "sessions": sessions, "feasibility": report}
    )

async def create_candidate(
    *,
    user_id: str,
    draft_id: str,
    idempotency_key: str,
    payload: GenerateCandidateRequest,
    db: AsyncSession,
) -> PlanCandidate:
    if db.in_transaction():
        await db.rollback()
    lock = _candidate_lock(user_id, draft_service.resolve_draft_uuid(draft_id))
    queued_at = datetime.now(UTC) if lock.locked() else None
    async with lock:
        return await _create_candidate(
            user_id=user_id,
            draft_id=draft_id,
            idempotency_key=idempotency_key,
            payload=payload,
            db=db,
            queued_at=queued_at,
        )


async def _create_candidate(
    *,
    user_id: str,
    draft_id: str,
    idempotency_key: str,
    payload: GenerateCandidateRequest,
    db: AsyncSession,
    queued_at: datetime | None,
) -> PlanCandidate:
    digest = _hash(
        "create_candidate", draft_id, payload.model_dump(mode="json", exclude_unset=True)
    )
    saved = await _receipt(db, user_id, idempotency_key, digest)
    if saved is not None:
        return PlanCandidate.model_validate(_candidate_payload(saved))
    _, draft = await _read_draft(db, user_id, draft_id)
    _require_draft(draft, payload.source_summary_revision, payload.source_planning_input_revision)
    horizon = _horizon(draft, payload.planning_horizon)
    source = await get_sources_fn()(
        db, user_id, draft, horizon, create_manual=True, context_ref=payload.calendar_context_ref
    )
    full_end = max(horizon.end_at, _full_project_end(draft))
    planning_horizon_days = max(
        1, math.ceil((horizon.end_at - horizon.start_at).total_seconds() / 86400)
    )
    total_project_days = max(1, math.ceil((full_end - horizon.start_at).total_seconds() / 86400))
    full_effective = compute_effective_free_intervals(
        source.availability,
        horizon.start_at,
        full_end,
        calendar_context=source.context,
        manual_busy=source.context.manual_busy_intervals,
        fixed_sessions=source.fixed_sessions,
        proactive_event_ids=source.proactive_event_ids,
    )
    full_free_with_gaps = subtract_fixed_session_gaps(
        full_effective,
        source.fixed_sessions,
        horizon.start_at,
        full_end,
        min_gap_seconds=900,
    )
    total_free_seconds = int(sum((b - a).total_seconds() for a, b in full_free_with_gaps))
    total_free_hours = round(total_free_seconds / 3600.0, 2)
    current_fingerprint = decomposition_fingerprint(draft)
    fingerprint: str | None = current_fingerprint
    previous = None
    plan_reasoning: str | None = None
    explicit_user_selected: list[str] | None = None
    prior_revision: tuple[UUID, int] | None = None
    decomposition_edited = False
    if payload.manual_steps is None and (not payload.force_redecompose or queued_at is not None):
        candidates = (
            select(CandidateRow)
            .where(
                CandidateRow.user_id == draft_service.resolve_user_uuid(user_id),
                CandidateRow.draft_id == draft_service.resolve_draft_uuid(draft_id),
                CandidateRow.schema_version == 2,
            )
            .order_by(CandidateRow.created_at.desc(), CandidateRow.id.desc())
            .limit(1)
        )
        if payload.force_redecompose and queued_at is not None:
            # Only join a matching force request that finished while this caller waited.
            previous = await db.scalar(candidates.where(CandidateRow.created_at >= queued_at))
            if previous is not None and (
                previous.feasibility.get("_decomposition_force_digest") != digest
                or _reuse_fingerprint(previous, draft, current_fingerprint) != current_fingerprint
                or not previous.steps
            ):
                previous = None
        elif payload.selected_step_keys is not None:
            previous = await db.scalar(
                candidates.where(
                    CandidateRow.source_summary_revision == draft.summary_revision,
                    CandidateRow.source_planning_input_revision == draft.planning_input_revision,
                )
            )
            if previous is None:
                raise _invalid("Cần có phương án nguồn trước khi chọn Steps.", "selected_step_keys")
        elif payload.reuse_candidate_id is not None:
            previous = await db.scalar(
                candidates.where(CandidateRow.id == _uuid(payload.reuse_candidate_id))
            )
            if previous is None:
                raise _error(
                    "RESOURCE_NOT_FOUND",
                    "Không tìm thấy phương án nguồn để tái sử dụng.",
                    status=404,
                    action="reload",
                )
        else:
            if draft.candidate_ref is not None:
                previous = await db.scalar(
                    candidates.where(CandidateRow.id == _uuid(draft.candidate_ref.candidate_id))
                )
            if previous is None:
                previous = await db.scalar(candidates)
            if previous is not None and (
                not previous.steps
                or _reuse_fingerprint(previous, draft, current_fingerprint) != current_fingerprint
                or (
                    previous.generation_tier == "tier_3_rule_based"
                    and not _has_decomposition_edits(previous)
                    # Double-tap shares this attempt; a later request may retry.
                    and (queued_at is None or previous.created_at < queued_at)
                )
            ):
                previous = None

    if previous is not None:
        old = _candidate_schema(previous, draft_id)
        prior_revision = (previous.id, previous.review_revision)
        decomposition_edited = _has_decomposition_edits(previous)
        # Giữ fingerprint của bước nguồn, kể cả khi client chỉ định candidate cũ.
        fingerprint = _reuse_fingerprint(previous, draft, current_fingerprint)
        plan_reasoning = old.plan_reasoning
        steps = [
            _with_step_buffer_fields(
                step.model_copy(update={"buffer_multiplier": source.preferences.buffer_multiplier})
            )
            for step in old.steps
        ]
        micro_tasks, tier, unexpanded = (
            _micro_tasks(previous),
            previous.generation_tier,
            old.unexpanded_scope,
        )
        if payload.selected_step_keys is not None:
            selected = _selection(steps, payload.selected_step_keys)
            explicit_user_selected = list(selected)
        else:
            selected, explicit_user_selected = _resolve_candidate_step_selection(
                previous, old, original_full_end=max(old.planning_horizon.end_at, full_end)
            )
    pace_basis = (
        await _candidate_pace_basis(db, user_id, source.preferences.buffer_multiplier)
        if previous is None or any(step.estimation_basis is None for step in steps)
        else {}
    )
    await db.rollback()
    if payload.manual_steps is not None:
        plan_reasoning = None
        steps = [
            _with_step_buffer_fields(
                CandidateStep(
                    client_step_key=f"step-{index + 1}",
                    title=item.title,
                    expected_output=item.expected_output,
                    order_index=index,
                    estimated_base_seconds=item.estimated_base_seconds,
                    remaining_base_seconds=item.estimated_base_seconds,
                    buffer_multiplier=source.preferences.buffer_multiplier,
                    estimate_source="user_confirmed",
                    status="pending",
                    estimation_rationale=_USER_ESTIMATE_RATIONALE,
                )
            )
            for index, item in enumerate(
                sorted(payload.manual_steps, key=lambda step: step.order_index)
            )
        ]
        micro_tasks, tier, unexpanded = {}, "manual_user", payload.unexpanded_scope
        selected = _selection(steps, None)
    elif previous is None:
        task_title_text = draft.summary.title or draft.summary.description or ""
        task_scope_text = "\n".join(
            v
            for v in (
                draft.summary.description,
                draft.summary.scope,
            )
            if v
        )
        focus_minutes = max(1, source.preferences.work_interval_seconds // 60)
        try:
            raw_decomposition = await get_ai_service().decompose_task(
                task_title=task_title_text,
                scope=task_scope_text,
                goal=draft.summary.goal,
                extra_requirements=draft.summary.extra_requirements,
                user_step_proposal=draft.user_step_proposal,
                user_focus_duration=focus_minutes,
                planning_horizon_days=planning_horizon_days,
                total_project_days=total_project_days,
                total_free_hours=total_free_hours,
            )
            decomposition = TaskDecompositionResult.model_validate(raw_decomposition)
            if any(
                not item.expected_output or not item.expected_output.strip()
                for item in decomposition.steps
            ):
                raise ValueError("Missing expected output")
        except (ValidationError, ValueError, TimeoutError) as exc:
            raise _error(
                "AI_UNAVAILABLE",
                "Chưa có kết quả chia bước hợp lệ; bản nháp được giữ nguyên.",
                503,
                "retry",
            ) from exc
        if decomposition.requires_clarification:
            question = (
                decomposition.clarification_question or "Bạn muốn chia các bước theo cách nào?"
            )
            raise AppError(
                status_code=422,
                code="DECOMPOSITION_REQUIRES_CLARIFICATION",
                message=question,
                next_action="clarify_step_proposal",
                field_errors=[FieldError(field_path="user_step_proposal", message=question)],
            )
        tier, unexpanded = decomposition.generation_tier, decomposition.unexpanded_scope
        plan_reasoning = decomposition.reasoning
        fallback_complexity_tier = classify_task_complexity(
            task_title=task_title_text,
            scope=task_scope_text,
            total_project_days=total_project_days,
        ).tier
        steps, micro_tasks = [], {}
        for index, item in enumerate(decomposition.steps):
            key = f"step-{index + 1}"
            if item.expected_output is None:
                raise _error("AI_UNAVAILABLE", "Bước chưa có đầu ra.", 503, "retry")
            steps.append(
                _with_step_buffer_fields(
                    CandidateStep(
                        client_step_key=key,
                        title=item.title,
                        expected_output=item.expected_output,
                        order_index=index,
                        estimated_base_seconds=item.estimated_base_seconds,
                        remaining_base_seconds=item.estimated_base_seconds,
                        buffer_multiplier=source.preferences.buffer_multiplier,
                        estimate_source="ai_suggested",
                        status="pending",
                        estimation_rationale=item.estimation_rationale,
                        complexity_tier=item.complexity_tier or fallback_complexity_tier,
                    )
                )
            )
            micro_tasks[key] = item.micro_task_prompt
        selected = _selection(steps, None)
    steps = [
        step.model_copy(
            update={"estimation_basis": pace_basis[classify_cognitive_group(step_title=step.title)]}
        )
        if step.estimation_basis is None
        else step
        for step in steps
    ]
    draft_title_text = draft.summary.title or draft.summary.description or ""
    tentative = PlanCandidate(
        candidate_id=str(uuid4()),
        draft_id=draft.draft_id,
        source_summary_revision=draft.summary_revision,
        source_planning_input_revision=draft.planning_input_revision,
        review_revision=1,
        decomposition_state="partial" if unexpanded else "complete",
        unexpanded_scope=unexpanded,
        steps=steps,
        sessions=[],
        planning_horizon=horizon,
        source_revisions=source.revisions,
        min_inter_session_gap_seconds=900,
        feasibility=FeasibilityReport(
            status="not_checked",
            fully_scheduled=False,
            verification_scope=CandidateVerificationScope(
                client_step_keys=selected, planning_horizon=horizon
            ),
        ),
        stale=False,
        user_step_proposal=draft.user_step_proposal,
        plan_reasoning=plan_reasoning,
        decomposition_reused=prior_revision is not None,
        reused_from_candidate_id=str(prior_revision[0]) if prior_revision is not None else None,
    )
    allow_slice_flag = explicit_user_selected is None and not unexpanded
    tentative = _reschedule(
        tentative,
        source,
        micro_tasks,
        selected,
        full_end=full_end,
        extra_requirements=draft.summary.extra_requirements,
        allow_horizon_slice=allow_slice_flag,
    )
    tentative = await _refine_recovery_with_extended_calendar(
        db=db,
        user_id=user_id,
        candidate=tentative,
        source=source,
        selected=selected,
        full_end=full_end,
        extra_requirements=draft.summary.extra_requirements,
    )
    tentative = await _enrich_candidate_sessions(tentative, draft_title_text)
    if db.in_transaction():
        await db.rollback()
    async with db.begin():
        await _lock_user(db, user_id)
        saved = await _receipt(db, user_id, idempotency_key, digest)
        if saved is not None:
            return PlanCandidate.model_validate(_candidate_payload(saved))
        draft_row, current = await _read_draft(db, user_id, draft_id)
        _require_draft(
            current, payload.source_summary_revision, payload.source_planning_input_revision
        )
        current_source = await get_sources_fn()(
            db, user_id, current, horizon, context_ref=source.revisions.calendar_context
        )
        if current_source.revisions != source.revisions:
            raise _error("SOURCE_CHANGED", "Nguồn đổi trong khi AI xử lý; cần tạo lại phương án.")
        if prior_revision is not None:
            current_review = await db.scalar(
                select(CandidateRow.review_revision).where(CandidateRow.id == prior_revision[0])
            )
            if current_review != prior_revision[1]:
                raise _error("SOURCE_CHANGED", "Bước đã được chỉnh sửa; cần tạo lại phương án.")
        candidate = tentative.model_copy(
            update={
                "draft_id": current.draft_id,
                "source_summary_revision": current.summary_revision,
                "source_planning_input_revision": current.planning_input_revision,
                "source_revisions": current_source.revisions,
                "user_step_proposal": current.user_step_proposal,
            }
        )
        db.add(
            CandidateRow(
                id=_uuid(candidate.candidate_id),
                user_id=draft_service.resolve_user_uuid(user_id),
                draft_id=draft_row.id,
                generation_tier=tier,
                **_candidate_values(
                    candidate,
                    micro_tasks,
                    user_selected_step_keys=explicit_user_selected,
                    decomposition_metadata={
                        "_decomposition_fingerprint": fingerprint,
                        "_decomposition_edited": decomposition_edited,
                        "_decomposition_force_digest": digest if payload.force_redecompose else None,
                    },
                ),
            )
        )
        await db.flush()
        await _update_draft(
            db,
            draft_row,
            current.model_copy(
                update={
                    "candidate_ref": CandidateRef(
                        candidate_id=candidate.candidate_id, review_revision=1
                    ),
                    "stage": "candidate_review",
                }
            ),
        )
        _record(
            db,
            user_id,
            idempotency_key,
            digest,
            "create_candidate",
            candidate,
            candidate_id=candidate.candidate_id,
        )
    return candidate


def _concrete_issues(candidate: PlanCandidate, source: PlanningSources) -> list[BlockingReason]:
    reasons: list[BlockingReason] = []

    def issue(code: str, message: str) -> None:
        if not any(item.code == code for item in reasons):
            reasons.append(BlockingReason(code=code, message=message))

    horizon = candidate.planning_horizon
    free = compute_effective_free_intervals(
        source.availability,
        horizon.start_at,
        horizon.end_at,
        calendar_context=source.context,
        manual_busy=source.context.manual_busy_intervals,
        fixed_sessions=source.fixed_sessions,
        proactive_event_ids=source.proactive_event_ids,
    )
    sessions = sorted(candidate.sessions, key=lambda item: item.scheduled_start)
    scope = candidate.feasibility.verification_scope
    if not isinstance(scope, CandidateVerificationScope):
        raise _invalid("Phạm vi Candidate không hợp lệ.")
    selected = set(scope.client_step_keys)
    ordered_steps = sorted(
        [step for step in candidate.steps if step.client_step_key in selected],
        key=lambda step: step.order_index,
    )
    if not sessions or not ordered_steps:
        issue("NO_SCHEDULE", "Chưa có lịch cụ thể trong phạm vi được duyệt.")
    previous_end = None
    for step in ordered_steps:
        if step.buffer_multiplier != source.preferences.buffer_multiplier:
            issue(
                "BUFFER_CONFIG_MISMATCH",
                "Buffer của bước không khớp cấu hình có hiệu lực; cần tính lại phương án.",
            )
        children = [item for item in sessions if item.client_step_key == step.client_step_key]
        expected_work = (
            calculate_buffered_work(
                step.remaining_base_seconds, step.buffer_multiplier, pace_multiplier=step.pace_multiplier
            )
            if step.remaining_base_seconds
            else 0
        )
        if sum(item.work_seconds for item in children) != expected_work:
            issue(
                "UNSCHEDULED_WORK",
                "Chưa xếp đủ thời gian làm việc của các bước trong phạm vi duyệt.",
            )
        if children and previous_end is not None and children[0].scheduled_start < previous_end:
            issue(
                "STEP_ORDER", "Bước sau không được bắt đầu trước khi bước trước có lịch hoàn tất."
            )
        if children:
            previous_end = children[-1].scheduled_end
    step_keys = {step.client_step_key for step in ordered_steps}
    for item in sessions:
        if item.client_step_key not in step_keys:
            issue("UNEXPECTED_SESSION", "Phiên không thuộc phạm vi được kiểm chứng.")
        if item.scheduled_start < datetime_cls().now(UTC):
            issue(
                "PAST_SESSION", "Giờ bắt đầu đã trôi qua; cần tính lại phương án trước khi duyệt."
            )
        if not any(
            interval.start_at <= item.scheduled_start and item.scheduled_end <= interval.end_at
            for interval in free
        ):
            issue(
                "OUTSIDE_AVAILABILITY", "Phiên phải nằm trọn trong giờ rảnh và không đè lịch bận."
            )
        rest_int = source.preferences.rest_interval_seconds
        if not item.segments or [
            segment.order_index for segment in item.segments
        ] != list(range(len(item.segments))):
            issue("INVALID_SEGMENTS", "Thứ tự các quãng làm/nghỉ không hợp lệ.")
        work_segments = [
            segment.duration_seconds for segment in item.segments if segment.kind == "work"
        ]
        rest_segments = [
            segment.duration_seconds for segment in item.segments if segment.kind == "rest"
        ]
        common_segments_ok = (
            bool(item.segments)
            and all(segment.duration_seconds > 0 for segment in item.segments)
            and sum(work_segments) == item.work_seconds
            and sum(rest_segments) == item.rest_seconds
            and item.work_seconds + item.rest_seconds == item.duration_seconds
            and bool(work_segments)
            and all(
                0 < value <= source.preferences.work_interval_seconds for value in work_segments
            )
            and item.segments[-1].kind == "work"
        )
        if rest_int == 0:
            rest_segments_ok = (
                not rest_segments
                and item.rest_seconds == 0
                and [segment.kind for segment in item.segments] == ["work"] * len(item.segments)
            )
        else:
            rest_segments_ok = (
                all(value == rest_int for value in rest_segments)
                and [segment.kind for segment in item.segments]
                == ["work" if index % 2 == 0 else "rest" for index in range(len(item.segments))]
            )
        if not (common_segments_ok and rest_segments_ok):
            issue(
                "INVALID_SEGMENTS", "Các quãng phải tuân theo cấu hình làm việc/nghỉ có hiệu lực."
            )
        for fixed in source.fixed_sessions:
            if not (
                item.scheduled_end + timedelta(seconds=900) <= fixed.scheduled_start
                or fixed.scheduled_end + timedelta(seconds=900) <= item.scheduled_start
            ):
                issue(
                    "SESSION_COLLISION",
                    "Phiên bị trùng hoặc chưa cách phiên đã chốt ít nhất 15 phút.",
                )
    for first, second in pairwise(sessions):
        if (second.scheduled_start - first.scheduled_end).total_seconds() < 900:
            issue("SESSION_COLLISION", "Hai phiên phải cách nhau ít nhất 15 phút, kể cả khác Task.")
    return reasons


def _review_feasibility(candidate: PlanCandidate, source: PlanningSources) -> PlanCandidate:
    reasons = get_concrete_issues_fn()(candidate, source)
    scope = candidate.feasibility.verification_scope
    all_steps_in_scope = isinstance(scope, CandidateVerificationScope) and {
        step.client_step_key for step in candidate.steps
    }.issubset(set(scope.client_step_keys))
    global_codes = {"TOTAL_DEFICIT", "FRAGMENTED_FREE_SLOTS"}
    global_reasons = [
        item for item in candidate.feasibility.blocking_reasons if item.code in global_codes
    ]
    def _clean_summary_lines(lines: list[str], old_msgs: set[str]) -> list[str]:
        return [
            line
            for line in lines
            if line not in old_msgs
            and not line.startswith("Còn thiếu ít nhất")
            and not line.startswith("Tổng quỹ rảnh lý thuyết đủ")
            and not line.startswith("Quỹ giờ rảnh hiện tại đáp ứng đủ")
            and not line.startswith("Khối lượng cần xếp")
            and not line.startswith("Phương án hiện chưa thỏa mãn")
        ]

    if not reasons:
        has_global_deficit = (candidate.feasibility.deficit_seconds or 0) > 0
        has_global_unscheduled = (candidate.feasibility.unscheduled_seconds or 0) > 0 or bool(
            candidate.feasibility.unscheduled_step_keys
        )
        old_blocking_msgs = {r.message for r in candidate.feasibility.blocking_reasons}
        if (source is None or not all_steps_in_scope) and (
            has_global_deficit or has_global_unscheduled
        ):
            preserved_status = "infeasible" if has_global_deficit else "search_inconclusive"
            reviewed_breakdown = candidate.feasibility.breakdown
            if reviewed_breakdown is not None:
                base_lines = _clean_summary_lines(
                    reviewed_breakdown.summary_lines, old_blocking_msgs
                )
                if global_reasons and global_reasons[0].message not in base_lines:
                    base_lines.append(global_reasons[0].message)
                reviewed_breakdown = reviewed_breakdown.model_copy(
                    update={"summary_lines": base_lines}
                )
            return candidate.model_copy(
                update={
                    "feasibility": candidate.feasibility.model_copy(
                        update={
                            "status": preserved_status,
                            "fully_scheduled": False,
                            "blocking_reasons": global_reasons,
                            "required_seconds": None,
                            "deficit_seconds": candidate.feasibility.deficit_seconds or 0,
                            "unscheduled_seconds": candidate.feasibility.unscheduled_seconds or 0,
                            "breakdown": reviewed_breakdown,
                        }
                    )
                }
            )

        reviewed_breakdown = candidate.feasibility.breakdown
        if reviewed_breakdown is not None and (
            candidate.feasibility.status != "feasible"
            or candidate.feasibility.required_seconds != sum(s.duration_seconds for s in candidate.sessions)
        ):
            base_lines = _clean_summary_lines(reviewed_breakdown.summary_lines, old_blocking_msgs)
            base_lines = [
                line for line in base_lines
                if not line.startswith(("Tổng thời lượng các phiên", "Tổng khối lượng cần xếp"))
                and "chưa tính nghỉ trong phiên" not in line
            ]
            base_lines.insert(0, _candidate_duration_line(
                sum(s.work_seconds for s in candidate.sessions),
                sum(s.rest_seconds for s in candidate.sessions),
            ))
            base_lines.append("Quỹ giờ rảnh hiện tại đáp ứng đủ toàn bộ các phiên dự kiến.")
            reviewed_breakdown = reviewed_breakdown.model_copy(
                update={"summary_lines": base_lines}
            )
        return candidate.model_copy(
            update={
                "feasibility": candidate.feasibility.model_copy(
                    update={
                        "status": "feasible",
                        "fully_scheduled": True,
                        "blocking_reasons": [],
                        "required_seconds": sum(
                            item.duration_seconds for item in candidate.sessions
                        ),
                        "unscheduled_seconds": 0,
                        "deficit_seconds": 0,
                        "unscheduled_step_keys": [],
                        "earliest_feasible_end_at": None,
                        "suggested_extra_free_seconds_per_day": None,
                        "breakdown": reviewed_breakdown,
                    }
                )
            }
        )

    has_global_unscheduled = (candidate.feasibility.unscheduled_seconds or 0) > 0 or bool(
        candidate.feasibility.unscheduled_step_keys
    )
    carry_global = any(item.code == "UNSCHEDULED_WORK" for item in reasons) or (
        (source is None or not all_steps_in_scope)
        and ((candidate.feasibility.deficit_seconds or 0) > 0 or has_global_unscheduled)
    )
    merged_reasons = list(global_reasons) if carry_global else []
    seen_codes = {reason.code for reason in merged_reasons}
    for item in reasons:
        if item.code not in seen_codes:
            seen_codes.add(item.code)
            merged_reasons.append(item)

    deficit_val = candidate.feasibility.deficit_seconds or 0
    has_deficit = deficit_val > 0 or any(item.code == "TOTAL_DEFICIT" for item in merged_reasons)
    has_unscheduled_work = any(item.code == "UNSCHEDULED_WORK" for item in reasons)
    infeasible_codes = {
        "SESSION_COLLISION",
        "OUTSIDE_AVAILABILITY",
        "STEP_ORDER",
        "PAST_SESSION",
        "INVALID_SEGMENTS",
    }
    if (
        any(item.code in infeasible_codes for item in reasons)
        or has_deficit
        or (has_unscheduled_work and deficit_val > 0)
    ):
        new_status = "infeasible"
    elif candidate.feasibility.status in {"feasible", "not_checked"}:
        new_status = "search_inconclusive"
    else:
        new_status = candidate.feasibility.status

    reviewed_breakdown = candidate.feasibility.breakdown
    old_blocking_msgs = {r.message for r in candidate.feasibility.blocking_reasons}
    if reviewed_breakdown is not None:
        base_lines = _clean_summary_lines(reviewed_breakdown.summary_lines, old_blocking_msgs)
        primary_msg = merged_reasons[0].message if merged_reasons else (
            "Phương án hiện chưa thỏa mãn toàn bộ ràng buộc lịch biểu."
        )
        if primary_msg not in base_lines:
            base_lines.append(primary_msg)
        reviewed_breakdown = reviewed_breakdown.model_copy(
            update={"summary_lines": base_lines}
        )

    report = candidate.feasibility.model_copy(
        update={
            "status": new_status,
            "fully_scheduled": False,
            "required_seconds": None,
            "blocking_reasons": merged_reasons,
            "deficit_seconds": deficit_val,
            "unscheduled_seconds": candidate.feasibility.unscheduled_seconds or 0,
            "breakdown": reviewed_breakdown,
        }
    )
    return candidate.model_copy(update={"feasibility": report})


async def _refine_recovery_with_extended_calendar(
    *,
    db: AsyncSession,
    user_id: str,
    candidate: PlanCandidate,
    source: PlanningSources,
    selected: list[str],
    full_end: datetime,
    extra_requirements: Sequence[str] | None,
) -> PlanCandidate:
    """Nạp lịch bận Google ngoài cửa sổ Context hiện tại để tinh chỉnh mốc nới hạn chót."""
    feas = candidate.feasibility
    if (
        feas.fully_scheduled
        or feas.earliest_feasible_end_at is None
        or not source.context.selected_calendar_sources
    ):
        return candidate
    ctx_end = source.context.query_start_end.end_at.astimezone(UTC)
    horizon = candidate.planning_horizon
    horizon_start = horizon.start_at.astimezone(UTC)
    if feas.earliest_feasible_end_at.astimezone(UTC) <= ctx_end:
        return candidate

    def unverified() -> PlanCandidate:
        reason = BlockingReason(
            code="CALENDAR_UNAVAILABLE",
            message="Chưa kiểm tra được lịch bận sau hạn cũ. Hãy cập nhật lịch để tìm mốc đủ giờ.",
        )
        return candidate.model_copy(
            update={
                "feasibility": feas.model_copy(
                    update={
                        "earliest_feasible_end_at": None,
                        "blocking_reasons": [*feas.blocking_reasons, reason],
                    }
                )
            }
        )

    ext_end = horizon_start + timedelta(days=settings.MAX_PLANNING_HORIZON_DAYS)
    if ext_end <= ctx_end:
        return unverified()

    try:
        ext_res = await ingest_calendar_sources(
            db,
            user_id,
            selected_sources=list(source.context.selected_calendar_sources),
            excluded_sources=list(source.context.excluded_sources),
            query_start=ctx_end,
            query_end=ext_end,
            manual_busy_intervals=list(source.context.manual_busy_intervals),
            user_tz_name=source.availability.timezone,
        )
    except Exception:
        return unverified()
    finally:
        await db.rollback()

    if ext_res.coverage_state not in {"complete", "manual_fallback"}:
        return unverified()

    merged_ctx = source.context.model_copy(
        update={
            "query_start_end": TimeInterval(
                start_at=source.context.query_start_end.start_at,
                end_at=ext_end,
            ),
            "event_snapshots": list(source.context.event_snapshots) + list(ext_res.event_snapshots),
            "busy_intervals": list(source.context.busy_intervals) + list(ext_res.busy_intervals),
        }
    )
    steps = [item for item in candidate.steps if item.client_step_key in selected]
    recovery_end = max(horizon.end_at, full_end)
    refined_end, refined_extra = compute_feasibility_recovery(
        feas,
        steps,
        source.availability,
        source.fixed_sessions,
        horizon.start_at,
        recovery_end,
        source.preferences,
        calendar_context=merged_ctx,
        manual_busy=merged_ctx.manual_busy_intervals,
        min_gap_seconds=candidate.min_inter_session_gap_seconds,
        extra_requirements=extra_requirements,
        input_timezone=source.availability.timezone,
        skip_deadline_extension=False,
        proactive_event_ids=source.proactive_event_ids,
        first_horizon_days=settings.MAX_PLANNING_HORIZON_DAYS,
        require_all_within_first_horizon=True,
    )
    if refined_end is not None and refined_end > ext_end:
        refined_end = None
    return candidate.model_copy(
        update={
            "feasibility": feas.model_copy(
                update={
                    "earliest_feasible_end_at": refined_end,
                    "suggested_extra_free_seconds_per_day": refined_extra,
                }
            )
        }
    )


async def apply_candidate_deadline(
    *,
    user_id: str,
    candidate_id: str,
    idempotency_key: str,
    payload: ApplyDeadlineSuggestionRequest,
    db: AsyncSession,
) -> PlanCandidate:
    """Áp dụng hạn chót đề xuất, giữ nguyên Steps đã chia (không gọi lại LLM) và tính lại lịch tức thì."""
    digest = _hash("apply_candidate_deadline", candidate_id, payload.model_dump(mode="json"))
    saved = await _receipt(db, user_id, idempotency_key, digest)
    if saved is not None:
        return PlanCandidate.model_validate(_candidate_payload(saved))

    cand_row, draft, candidate = await _read_candidate(db, user_id, candidate_id)
    _require_draft(
        draft, candidate.source_summary_revision, candidate.source_planning_input_revision
    )
    if payload.expected_review_revision != candidate.review_revision:
        raise _error("REVISION_CONFLICT", "Phiên bản phương án đã thay đổi.")
    if candidate.stale:
        raise _error("SOURCE_CHANGED", "Phương án cũ cần tạo lại theo hợp đồng mới.")

    target_deadline = payload.deadline_at or candidate.feasibility.earliest_feasible_end_at
    if target_deadline is None:
        if any(r.code == "CALENDAR_UNAVAILABLE" for r in candidate.feasibility.blocking_reasons):
            raise _error(
                "CALENDAR_UNAVAILABLE",
                "Chưa kiểm tra được lịch bận sau hạn cũ. Hãy cập nhật lịch để tìm mốc đủ giờ.",
                503,
                "retry_or_review_calendar_sources",
            )
        raise _error(
            "NO_DEADLINE_SUGGESTION",
            "Chưa tìm được mốc đủ giờ. Hãy kiểm tra lịch bận hoặc bổ sung giờ rảnh.",
            action="review_feasibility",
        )
    tc = draft.summary.time_constraint
    if tc is None:
        raise _invalid("Thiếu ràng buộc thời gian.")
    target_utc = target_deadline.astimezone(UTC)
    if target_utc <= max(tc.start_at, candidate.planning_horizon.start_at, datetime_cls().now(UTC)):
        raise _invalid(
            "Hạn chót mới phải nằm sau mốc bắt đầu và thời điểm hiện tại.",
            "deadline_at",
        )

    new_tc = (
        tc.model_copy(update={"deadline_at": target_deadline})
        if tc.kind == "deadline"
        else tc.model_copy(update={"finish_by_at": target_deadline})
    )
    next_summary_rev = draft.summary_revision + 1
    updated_draft = draft.model_copy(
        update={
            "summary": draft.summary.model_copy(update={"time_constraint": new_tc}),
            "summary_revision": next_summary_rev,
            "summary_confirmed_revision": next_summary_rev,
        }
    )
    # Khi áp dụng, kiểm tra trọn phương án tới hạn mới (tối đa 21 ngày).
    # Chỉ xếp được một phần trong chặng mặc định không phải là bằng chứng đủ giờ.
    new_horizon = _horizon(
        updated_draft,
        TimeInterval(start_at=candidate.planning_horizon.start_at, end_at=target_deadline),
    )
    new_full_end = max(new_horizon.end_at, _full_project_end(updated_draft))

    micro_tasks = _micro_tasks(cand_row)
    tier = cand_row.generation_tier
    prev_ctx_ref = candidate.source_revisions.calendar_context
    unexpanded = candidate.unexpanded_scope
    plan_reasoning = candidate.plan_reasoning
    draft_title_text = updated_draft.summary.title or updated_draft.summary.description or ""
    cand_steps = list(candidate.steps)
    original_full_end = max(candidate.planning_horizon.end_at, _full_project_end(draft))
    _, explicit_user_selected = _resolve_candidate_step_selection(
        cand_row, candidate, original_full_end=original_full_end
    )
    initial_source = await get_sources_fn()(
        db,
        user_id,
        draft,
        candidate.planning_horizon,
        context_ref=prev_ctx_ref,
        read_only=True,
    )
    await db.rollback()
    if initial_source.revisions != candidate.source_revisions:
        raise _error(
            "SOURCE_CHANGED",
            "Nguồn lập lịch đã đổi. Hãy tạo lại phương án để kiểm tra hạn mới.",
        )

    context_window = initial_source.context.query_start_end
    refreshed_ctx_model: CalendarContext | None = None
    if prev_ctx_ref is not None and (
        updated_draft.summary.availability is not None
        or context_window.end_at.astimezone(UTC) < new_horizon.end_at.astimezone(UTC)
        or context_window.start_at.astimezone(UTC) > new_horizon.start_at.astimezone(UTC)
    ):
        prev_selected_sources = list(initial_source.context.selected_calendar_sources)
        prev_excluded = list(initial_source.context.excluded_sources)
        prev_manual_busy = list(initial_source.context.manual_busy_intervals)
        if prev_selected_sources:
            unavailable = _error(
                "CALENDAR_UNAVAILABLE",
                "Không thể kiểm tra lịch bận cho hạn mới. Hãy thử lại hoặc xem lại nguồn lịch.",
                503,
                "retry_or_review_calendar_sources",
            )
            try:
                ing = await ingest_calendar_sources(
                    db,
                    user_id,
                    selected_sources=prev_selected_sources,
                    excluded_sources=prev_excluded,
                    query_start=new_horizon.start_at,
                    query_end=new_horizon.end_at,
                    manual_busy_intervals=prev_manual_busy,
                    user_tz_name=initial_source.availability.timezone,
                )
            except (OSError, RuntimeError) as exc:
                raise unavailable from exc
            finally:
                await db.rollback()
            if ing.coverage_state not in {"complete", "manual_fallback"}:
                raise unavailable
            busy_iv = ing.busy_intervals
            ev_snaps = ing.event_snapshots
            cal_errs = ing.calendar_errors
            cov_state = ing.coverage_state
        else:
            from app.schemas.calendar import BusyInterval, BusyIntervalSource
            from app.services.planning.calendar_ingestion import (
                clip_busy_interval,
                merge_busy_intervals,
            )

            q_s_utc = new_horizon.start_at.astimezone(UTC)
            q_e_utc = new_horizon.end_at.astimezone(UTC)
            man_ivs = []
            for mb in prev_manual_busy:
                clipped = clip_busy_interval(mb.start_at, mb.end_at, q_s_utc, q_e_utc)
                if clipped:
                    man_ivs.append(
                        BusyInterval(
                            start_at=clipped[0],
                            end_at=clipped[1],
                            source=BusyIntervalSource(
                                kind="manual", client_interval_id=mb.client_interval_id
                            ),
                        )
                    )
            busy_iv = merge_busy_intervals(man_ivs)
            ev_snaps = []
            cal_errs = []
            cov_state = "manual_only"

        refreshed_ctx_model = CalendarContext(
            context_id=str(uuid4()),
            revision=1,
            availability_ref=(
                initial_source.context.availability_ref
                if updated_draft.summary.availability is None
                else None
            ),
            source_draft_id=(
                updated_draft.draft_id if updated_draft.summary.availability is not None else None
            ),
            source_summary_revision=(
                next_summary_rev if updated_draft.summary.availability is not None else None
            ),
            availability_snapshot=updated_draft.summary.availability,
            query_start_end=new_horizon,
            fetched_at=datetime_cls().now(UTC),
            selected_calendar_ids=[s.google_calendar_id for s in prev_selected_sources],
            selected_calendar_sources=prev_selected_sources,
            busy_intervals=busy_iv,
            event_snapshots=ev_snaps,
            manual_busy_intervals=prev_manual_busy,
            excluded_sources=prev_excluded,
            calendar_errors=cal_errs,
            sync_state="valid",
            coverage_state=cov_state,
        )

    plan_context = refreshed_ctx_model or initial_source.context
    plan_source_revs = SourceRevisions(
        availability=initial_source.revisions.availability,
        preferences=initial_source.revisions.preferences,
        schedule=initial_source.revisions.schedule,
        calendar_context=CalendarContextRef(
            context_id=plan_context.context_id,
            revision=plan_context.revision,
        ),
    )
    plan_sources = PlanningSources(
        availability=initial_source.availability,
        preferences=initial_source.preferences,
        context=plan_context,
        revisions=plan_source_revs,
        fixed_sessions=initial_source.fixed_sessions,
        proactive_event_ids=initial_source.proactive_event_ids,
    )

    steps = [
        _with_step_buffer_fields(
            step.model_copy(update={"buffer_multiplier": plan_sources.preferences.buffer_multiplier})
        )
        for step in cand_steps
    ]
    selected = (
        _selection(steps, explicit_user_selected)
        if explicit_user_selected is not None
        else _selection(steps, None)
    )
    tentative = PlanCandidate(
        candidate_id=str(uuid4()),
        draft_id=updated_draft.draft_id,
        source_summary_revision=next_summary_rev,
        source_planning_input_revision=updated_draft.planning_input_revision,
        review_revision=1,
        decomposition_state="partial" if unexpanded else "complete",
        unexpanded_scope=unexpanded,
        steps=steps,
        sessions=[],
        planning_horizon=new_horizon,
        source_revisions=plan_source_revs,
        min_inter_session_gap_seconds=900,
        feasibility=FeasibilityReport(
            status="not_checked",
            fully_scheduled=False,
            verification_scope=CandidateVerificationScope(
                client_step_keys=selected, planning_horizon=new_horizon
            ),
        ),
        stale=False,
        user_step_proposal=updated_draft.user_step_proposal,
        plan_reasoning=plan_reasoning,
        decomposition_reused=True,
        reused_from_candidate_id=candidate_id,
    )
    tentative = _reschedule(
        tentative,
        plan_sources,
        micro_tasks,
        selected,
        full_end=new_full_end,
        extra_requirements=updated_draft.summary.extra_requirements,
    )
    concrete_issues = get_concrete_issues_fn()(tentative, plan_sources)
    if (
        tentative.feasibility.status != "feasible"
        or not tentative.feasibility.fully_scheduled
        or concrete_issues
    ):
        tentative = await _refine_recovery_with_extended_calendar(
            db=db,
            user_id=user_id,
            candidate=tentative,
            source=plan_sources,
            selected=selected,
            full_end=new_full_end,
            extra_requirements=updated_draft.summary.extra_requirements,
        )
        earliest = tentative.feasibility.earliest_feasible_end_at
        deficit_mins = (
            max(1, math.ceil((tentative.feasibility.deficit_seconds or 0) / 60))
            if (tentative.feasibility.deficit_seconds or 0) > 0
            else 0
        )
        local_tz = _resolve_tz(plan_sources.availability.timezone)
        if earliest is not None:
            msg = (
                f"Hạn chót {target_utc.astimezone(local_tz).strftime('%d/%m/%Y %H:%M')} "
                "vẫn chưa đủ thời gian cho phạm vi bước đã chọn; "
                f"mốc khả thi sớm nhất là {earliest.astimezone(local_tz).strftime('%d/%m/%Y %H:%M')}."
            )
        elif deficit_mins > 0:
            msg = (
                f"Hạn chót mới vẫn còn thiếu khoảng {deficit_mins} phút "
                "để xếp đủ phạm vi bước đã chọn."
            )
        elif concrete_issues:
            msg = concrete_issues[0].message
        else:
            msg = (
                "Hạn chót mới chưa đủ thời gian khả dụng "
                "để xếp đủ lịch trong phạm vi bước đã chọn."
            )
        raise _error("DEADLINE_INFEASIBLE", msg, 409, "review_feasibility")

    tentative = await _enrich_candidate_sessions(tentative, draft_title_text)

    owner_uuid = draft_service.resolve_user_uuid(user_id)
    if db.in_transaction():
        await db.rollback()
    async with db.begin():
        await _lock_user(db, user_id)
        saved = await _receipt(db, user_id, idempotency_key, digest)
        if saved is not None:
            return PlanCandidate.model_validate(_candidate_payload(saved))
        live_cand_row, live_draft, live_candidate = await _read_candidate(db, user_id, candidate_id)
        if live_candidate.stale:
            raise _error("SOURCE_CHANGED", "Phương án cũ cần tạo lại theo hợp đồng mới.")
        _require_draft(
            live_draft,
            live_candidate.source_summary_revision,
            live_candidate.source_planning_input_revision,
        )
        if payload.expected_review_revision != live_candidate.review_revision:
            raise _error("REVISION_CONFLICT", "Phiên bản phương án đã thay đổi.")
        if (
            live_draft.summary_revision != draft.summary_revision
            or live_draft.planning_input_revision != draft.planning_input_revision
        ):
            raise _error("SOURCE_CHANGED", "Nguồn đổi trong lúc tính lại lịch; cần thử lại.")
        live_source = await get_sources_fn()(
            db,
            user_id,
            live_draft,
            live_candidate.planning_horizon,
            context_ref=initial_source.revisions.calendar_context,
        )
        if live_source.revisions.schedule != initial_source.revisions.schedule:
            raise _error("SOURCE_CHANGED", "Lịch chính thức đã thay đổi; cần tạo lại phương án.")
        if live_source.revisions != initial_source.revisions:
            raise _error("SOURCE_CHANGED", "Nguồn lập lịch đã đổi; cần tạo lại phương án.")

        final_ctx_ref = plan_source_revs.calendar_context
        if refreshed_ctx_model is not None:
            if updated_draft.summary.availability is not None:
                await db.execute(
                    update(PlanningContextRow)
                    .where(
                        PlanningContextRow.user_id == owner_uuid,
                        PlanningContextRow.source_draft_id
                        == draft_service.resolve_draft_uuid(updated_draft.draft_id),
                        PlanningContextRow.query_start < new_horizon.end_at,
                        PlanningContextRow.query_end > new_horizon.start_at,
                        PlanningContextRow.sync_state == "valid",
                    )
                    .values(sync_state="superseded")
                )
            db.add(_context_row(user_id, refreshed_ctx_model))
            await db.flush()
            final_ctx_ref = CalendarContextRef(
                context_id=refreshed_ctx_model.context_id,
                revision=refreshed_ctx_model.revision,
            )

        final_source_revs = SourceRevisions(
            availability=initial_source.revisions.availability,
            preferences=initial_source.revisions.preferences,
            schedule=initial_source.revisions.schedule,
            calendar_context=final_ctx_ref,
        )
        new_candidate = tentative.model_copy(update={"source_revisions": final_source_revs})
        db.add(
            CandidateRow(
                id=_uuid(new_candidate.candidate_id),
                user_id=owner_uuid,
                draft_id=live_cand_row.draft_id,
                generation_tier=tier,
                **_candidate_values(
                    new_candidate,
                    micro_tasks,
                    user_selected_step_keys=explicit_user_selected,
                    decomposition_metadata={
                        "_decomposition_fingerprint": _reuse_fingerprint(
                            live_cand_row, live_draft, decomposition_fingerprint(live_draft)
                        ),
                        "_decomposition_edited": _has_decomposition_edits(live_cand_row),
                    },
                ),
            )
        )
        await db.flush()

        draft_row_db, _ = await _read_draft(db, user_id, str(live_cand_row.draft_id))
        final_draft = updated_draft.model_copy(
            update={
                "candidate_ref": CandidateRef(
                    candidate_id=new_candidate.candidate_id, review_revision=1
                ),
                "stage": "candidate_review",
            }
        )
        changed = await db.scalar(
            update(DraftRow)
            .where(
                DraftRow.id == draft_row_db.id,
                DraftRow.user_id == owner_uuid,
                DraftRow.revision == draft_row_db.revision,
            )
            .values(
                summary=draft_service._serialize_summary_payload(final_draft),
                summary_revision=next_summary_rev,
                summary_confirmed_revision=next_summary_rev,
                stage=final_draft.stage,
                revision=DraftRow.revision + 1,
            )
            .returning(DraftRow.id)
            .execution_options(synchronize_session=False)
        )
        if changed is None:
            raise _error("REVISION_CONFLICT", "Bản nháp đã thay đổi trong lúc xử lý.")
        _record(
            db,
            user_id,
            idempotency_key,
            digest,
            "apply_candidate_deadline",
            new_candidate,
            candidate_id=new_candidate.candidate_id,
        )
    return new_candidate
